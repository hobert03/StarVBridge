import Cocoa
import Metal
import MetalKit
import CoreGraphics
import CoreVideo
import CoreMedia
import ScreenCaptureKit
import Carbon
import QuartzCore
import simd
import Darwin
import os

// MARK: - IMU Axis Mapping Constants
// Input from mac_starv_imu.py: UDP 127.0.0.1:29555, little-endian 4x float32 (w, x, y, z).
// Confirmed against libmonado-service.so (view_hid_imu_callback / q_mount = q_x(-90 deg)).
enum IMUMapping {
    static let udpPort: UInt16 = 29555

    static let camXFromIMUAxis: Int = 0   // Pitch axis
    static let camXSign: Float = 1.0

    static let camYFromIMUAxis: Int = 2   // Yaw axis
    static let camYSign: Float = 1.0

    static let camZFromIMUAxis: Int = 1   // Roll axis
    static let camZSign: Float = -1.0

    static let invertCameraRotation: Bool = true
}

// MARK: - Display Modes & Optical Constants
// StarV View optical horizontal FOV from libmonado-service.so (mm_hmd_view_create): 0.759218 rad = 43.5 deg
// Matching 16:9 vertical FOV: 2 * atan(tan(43.5 deg / 2) * 9 / 16) = 25.297 deg (for 1:1 spatial lock)
enum DisplayMode: Int, CaseIterable {
    case single16x9 = 1
    case single21x9 = 2
    case triple16x9 = 3

    var title: String {
        switch self {
        case .single16x9: return "16:9 (1920×1080)"
        case .single21x9: return "21:9 (2560×1080)"
        case .triple16x9: return "16:9 × 3 多屏"
        }
    }

    var shortTitle: String {
        switch self {
        case .single16x9: return "16:9 單屏"
        case .single21x9: return "21:9 超寬"
        case .triple16x9: return "16:9 × 3"
        }
    }

    var screenSpecs: [(name: String, width: UInt32, height: UInt32, yawDeg: Float)] {
        switch self {
        case .single16x9:
            return [("StarV 16:9", 1920, 1080, 0.0)]
        case .single21x9:
            return [("StarV 21:9", 2560, 1080, 0.0)]
        case .triple16x9:
            // Each 16:9 quad at R=2.55 spans 38.4 deg; +/-41.5 deg places Left/Center/Right with ~3 deg gap.
            return [
                ("StarV Left",   1920, 1080,  41.5),
                ("StarV Center", 1920, 1080,   0.0),
                ("StarV Right",  1920, 1080, -41.5),
            ]
        }
    }
}

enum StabilizationMode: Int, CaseIterable {
    case standard = 0
    case smooth = 1
    case vehicle = 2

    var title: String {
        switch self {
        case .standard: return "標準 3DoF"
        case .smooth:   return "防抖平滑"
        case .vehicle:  return "防暈車浪"
        }
    }
}

enum ViewConfig {
    static let virtualRefreshHz: Double = 60.0
    static let fovYDegrees: Float = 25.297
    static let quadHeight: Float = 1.0
    static let quadDistance: Float = 2.55
    static let preferredExternalNames = ["XGG", "StarV", "MYVU", "View"]
}

// MARK: - Metal Shader
private let metalShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VertexIn {
    float3 position [[attribute(0)]];
    float2 texCoord [[attribute(1)]];
};

struct VertexOut {
    float4 position [[position]];
    float2 texCoord;
};

struct Uniforms {
    float4x4 mvp;
};

vertex VertexOut vertex_main(VertexIn in [[stage_in]],
                             constant Uniforms &u [[buffer(1)]]) {
    VertexOut out;
    out.position = u.mvp * float4(in.position, 1.0);
    out.texCoord = in.texCoord;
    return out;
}

fragment float4 fragment_main(VertexOut in [[stage_in]],
                              texture2d<float> screenTex [[texture(0)]]) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    return screenTex.sample(s, in.texCoord);
}
"""

// MARK: - Math & Flat Quad Geometry
private func perspectiveMatrix(fovYRadians: Float, aspect: Float, nearZ: Float, farZ: Float) -> simd_float4x4 {
    let yScale = 1.0 / tan(fovYRadians * 0.5)
    let xScale = yScale / max(aspect, 0.001)
    let zRange = farZ - nearZ
    let zScale = -(farZ + nearZ) / zRange
    let wzScale = -2.0 * farZ * nearZ / zRange
    return simd_float4x4(columns: (
        SIMD4<Float>(xScale, 0, 0, 0),
        SIMD4<Float>(0, yScale, 0, 0),
        SIMD4<Float>(0, 0, zScale, -1),
        SIMD4<Float>(0, 0, wzScale, 0)
    ))
}

private func rotationYMatrix(_ radians: Float) -> simd_float4x4 {
    let c = cos(radians)
    let s = sin(radians)
    return simd_float4x4(columns: (
        SIMD4<Float>( c, 0, -s, 0),
        SIMD4<Float>( 0, 1,  0, 0),
        SIMD4<Float>( s, 0,  c, 0),
        SIMD4<Float>( 0, 0,  0, 1)
    ))
}

private func shortestSlerp(_ from: simd_quatf, _ to: simd_quatf, t: Float) -> simd_quatf {
    let clampedT = max(0.0, min(1.0, t))
    let target = simd_dot(from, to) < 0 ? simd_quatf(vector: -to.vector) : to
    return simd_normalize(simd_slerp(from, target, clampedT))
}

private struct Vertex {
    var position: SIMD3<Float>
    var texCoord: SIMD2<Float>
}

private func buildFlatQuad(aspect: Float, height: Float, distance: Float) -> ([Vertex], [UInt16]) {
    let halfH = height * 0.5
    let halfW = halfH * aspect
    let z = -distance
    let vertices = [
        Vertex(position: SIMD3<Float>(-halfW,  halfH, z), texCoord: SIMD2<Float>(0, 0)),
        Vertex(position: SIMD3<Float>( halfW,  halfH, z), texCoord: SIMD2<Float>(1, 0)),
        Vertex(position: SIMD3<Float>(-halfW, -halfH, z), texCoord: SIMD2<Float>(0, 1)),
        Vertex(position: SIMD3<Float>( halfW, -halfH, z), texCoord: SIMD2<Float>(1, 1)),
    ]
    let indices: [UInt16] = [0, 2, 1, 1, 2, 3]
    return (vertices, indices)
}

// MARK: - UDP Quaternion Receiver + Anti-Motion-Sickness Smoothing
final class UDPQuaternionReceiver: @unchecked Sendable {
    private var lock = os_unfair_lock_s()
    private var latestCameraQuat = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var yawCenterQuat = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var targetYawCenterQuat = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var deadzoneQuat = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var smoothedRelQuat = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)

    private var hasReceived = false
    private var lastPacketTime: CFTimeInterval = 0
    private var lastFrameTime: CFTimeInterval = 0
    private var running = true
    private let port: UInt16
    private var sockFD: Int32 = -1

    // Stabilization parameters (thread-safe via lock)
    private var _stabilizationMode: StabilizationMode = .smooth
    private var _smoothness: Float = 0.55         // 0.0 (snappy) .. 1.0 (ultra smooth)
    private var _lockHorizonRoll: Bool = false    // Suppress roll tilt for vehicle comfort
    private var _vehicleYawFollow: Bool = false   // Gently glide yaw center during vehicle turns

    var stabilizationMode: StabilizationMode {
        get { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return _stabilizationMode }
        set { os_unfair_lock_lock(&lock); _stabilizationMode = newValue; os_unfair_lock_unlock(&lock) }
    }

    var smoothness: Float {
        get { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return _smoothness }
        set { os_unfair_lock_lock(&lock); _smoothness = max(0, min(1, newValue)); os_unfair_lock_unlock(&lock) }
    }

    var lockHorizonRoll: Bool {
        get { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return _lockHorizonRoll }
        set { os_unfair_lock_lock(&lock); _lockHorizonRoll = newValue; os_unfair_lock_unlock(&lock) }
    }

    var vehicleYawFollow: Bool {
        get { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return _vehicleYawFollow }
        set { os_unfair_lock_lock(&lock); _vehicleYawFollow = newValue; os_unfair_lock_unlock(&lock) }
    }

    var isReceiving: Bool {
        os_unfair_lock_lock(&lock)
        let active = hasReceived && (CACurrentMediaTime() - lastPacketTime < 1.0)
        os_unfair_lock_unlock(&lock)
        return active
    }

    init(port: UInt16 = IMUMapping.udpPort) {
        self.port = port
    }

    private static func mapIMUToCamera(_ q: simd_quatf) -> simd_quatf {
        let comps = [q.imag.x, q.imag.y, q.imag.z]
        let cx = comps[IMUMapping.camXFromIMUAxis] * IMUMapping.camXSign
        let cy = comps[IMUMapping.camYFromIMUAxis] * IMUMapping.camYSign
        let cz = comps[IMUMapping.camZFromIMUAxis] * IMUMapping.camZSign
        return simd_normalize(simd_quatf(ix: cx, iy: cy, iz: cz, r: q.real))
    }

    private static func extractYawQuat(_ q: simd_quatf) -> simd_quatf {
        let fwd = q.act(SIMD3<Float>(0, 0, -1))
        let horizSq = fwd.x * fwd.x + fwd.z * fwd.z
        guard horizSq > 1e-6 else {
            return simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        }
        let yaw = atan2(-fwd.x, -fwd.z)
        return simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
    }

    /// Removes local roll around forward axis so bumpy swaying doesn't tilt the virtual horizon.
    private static func removeRoll(_ q: simd_quatf) -> simd_quatf {
        let fwd = simd_normalize(q.act(SIMD3<Float>(0, 0, -1)))
        let worldUp = SIMD3<Float>(0, 1, 0)
        let rightRaw = simd_cross(fwd, worldUp)
        let rightLen = simd_length(rightRaw)
        guard rightLen > 1e-4 else { return q }
        let right = rightRaw / rightLen
        let up = simd_cross(right, fwd)
        let rotMat = simd_float3x3(columns: (right, up, -fwd))
        return simd_normalize(simd_quatf(rotMat))
    }

    func start() {
        let listenPort = self.port
        Thread.detachNewThread { [weak self] in
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            guard fd >= 0 else {
                perror("socket")
                return
            }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = listenPort.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

            let bindRes = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRes == 0 else {
                perror("bind UDP 127.0.0.1:\(listenPort)")
                close(fd)
                return
            }

            if let self = self {
                os_unfair_lock_lock(&self.lock)
                self.sockFD = fd
                os_unfair_lock_unlock(&self.lock)
            }
            print("Listening UDP 127.0.0.1:\(listenPort) for (w, x, y, z) float32 quaternions...")

            var buf = [Float](repeating: 0, count: 4)
            while let self = self {
                os_unfair_lock_lock(&self.lock)
                let stillRunning = self.running
                os_unfair_lock_unlock(&self.lock)
                if !stillRunning { break }

                let n = recv(fd, &buf, 16, 0)
                if n == 16 {
                    let rawQ = simd_normalize(simd_quatf(ix: buf[1], iy: buf[2], iz: buf[3], r: buf[0]))
                    let camQ = Self.mapIMUToCamera(rawQ)
                    let now = CACurrentMediaTime()
                    os_unfair_lock_lock(&self.lock)
                    self.latestCameraQuat = camQ
                    self.lastPacketTime = now
                    if !self.hasReceived {
                        let yq = Self.extractYawQuat(camQ)
                        self.yawCenterQuat = yq
                        self.targetYawCenterQuat = yq
                        self.hasReceived = true
                        print("Received first IMU quaternion -> initial yaw centered")
                    }
                    os_unfair_lock_unlock(&self.lock)
                } else if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
            }
            close(fd)
        }
    }

    func stop() {
        os_unfair_lock_lock(&lock)
        running = false
        let fd = sockFD
        sockFD = -1
        os_unfair_lock_unlock(&lock)
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }

    func recenterYaw() {
        os_unfair_lock_lock(&lock)
        targetYawCenterQuat = Self.extractYawQuat(latestCameraQuat)
        os_unfair_lock_unlock(&lock)
        print("Yaw recentered (smooth transition)")
    }

    func viewMatrix() -> simd_float4x4 {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(&lock)
        let dt = lastFrameTime > 0 ? Float(min(0.05, max(0.001, now - lastFrameTime))) : Float(1.0 / 60.0)
        lastFrameTime = now

        let mode = _stabilizationMode
        let smooth = _smoothness
        let rollLocked = _lockHorizonRoll
        let yawFollow = _vehicleYawFollow
        let camQ = latestCameraQuat

        // 1. Optional gentle vehicle yaw follow (slowly brings screen back during car/train turns)
        if yawFollow {
            let liveYaw = Self.extractYawQuat(camQ)
            let followAlpha = 1.0 - pow(1.0 - 0.009, dt * 60.0)
            targetYawCenterQuat = shortestSlerp(targetYawCenterQuat, liveYaw, t: followAlpha)
        }

        // 2. Smooth yaw-recenter transition (no jarring snap when recentering)
        let recenterAlpha = 1.0 - pow(1.0 - 0.20, dt * 60.0)
        yawCenterQuat = shortestSlerp(yawCenterQuat, targetYawCenterQuat, t: recenterAlpha)

        // 3. Relative orientation + optional horizon roll lock
        var relTarget = simd_normalize(simd_inverse(yawCenterQuat) * camQ)
        if rollLocked {
            relTarget = Self.removeRoll(relTarget)
        }

        // 4. Micro-vibration deadzone in smooth/vehicle modes
        let deadzoneRad: Float
        switch mode {
        case .standard: deadzoneRad = 0.0
        case .smooth:   deadzoneRad = 0.12 * .pi / 180.0
        case .vehicle:  deadzoneRad = 0.45 * .pi / 180.0
        }

        if deadzoneRad > 0 {
            let d = abs(simd_dot(deadzoneQuat, relTarget))
            let deltaAngle = 2.0 * acos(min(1.0, d))
            if deltaAngle > deadzoneRad {
                let excessFrac = (deltaAngle - deadzoneRad) / deltaAngle
                deadzoneQuat = shortestSlerp(deadzoneQuat, relTarget, t: excessFrac)
            }
            relTarget = deadzoneQuat
        } else {
            deadzoneQuat = relTarget
        }

        // 5. Velocity-adaptive SLERP (calm when still, responsive when turning head)
        let dotVal = abs(simd_dot(smoothedRelQuat, relTarget))
        let diffAngle = 2.0 * acos(min(1.0, dotVal))

        let baseMinAlpha: Float
        let baseMaxAlpha: Float
        switch mode {
        case .standard:
            baseMinAlpha = 0.55 - smooth * 0.30
            baseMaxAlpha = 0.92
        case .smooth:
            baseMinAlpha = 0.24 - smooth * 0.15
            baseMaxAlpha = 0.78 - smooth * 0.20
        case .vehicle:
            baseMinAlpha = 0.14 - smooth * 0.08
            baseMaxAlpha = 0.62 - smooth * 0.22
        }

        let speedFactor = min(1.0, diffAngle / (8.0 * .pi / 180.0))
        let alphaPer60Hz = baseMinAlpha + (baseMaxAlpha - baseMinAlpha) * speedFactor
        let dtAlpha = 1.0 - pow(1.0 - max(0.03, min(0.98, alphaPer60Hz)), dt * 60.0)

        smoothedRelQuat = shortestSlerp(smoothedRelQuat, relTarget, t: dtAlpha)
        let outQ = smoothedRelQuat
        os_unfair_lock_unlock(&lock)

        let qView = IMUMapping.invertCameraRotation ? simd_inverse(outQ) : outQ
        return simd_matrix4x4(qView)
    }
}

// MARK: - Per-Display ScreenCaptureKit Stream Slot
final class CaptureSlot: NSObject, SCStreamOutput, @unchecked Sendable {
    let displayID: CGDirectDisplayID
    private let textureCache: CVMetalTextureCache?
    private let captureQueue: DispatchQueue
    private var texLock = os_unfair_lock_s()
    private var currentTexture: MTLTexture?
    private var currentCVTex: CVMetalTexture?
    private var stream: SCStream?
    private var isStopped = false

    init(displayID: CGDirectDisplayID, index: Int, textureCache: CVMetalTextureCache?) {
        self.displayID = displayID
        self.textureCache = textureCache
        self.captureQueue = DispatchQueue(label: "com.starv.starvbridge.scstream.\(index)", qos: .userInteractive)
        super.init()
    }

    func start(with scDisplay: SCDisplay) async throws {
        guard !isStopped else { return }
        let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = scDisplay.width
        cfg.height = scDisplay.height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: Int32(ViewConfig.virtualRefreshHz))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = true
        cfg.queueDepth = 3

        let scStream = SCStream(filter: filter, configuration: cfg, delegate: nil)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await scStream.startCapture()
        if isStopped {
            try? await scStream.stopCapture()
            return
        }
        self.stream = scStream
        print("ScreenCaptureKit capturing display id=\(scDisplay.displayID) (\(scDisplay.width)x\(scDisplay.height))")
    }

    func stop() {
        isStopped = true
        let active = stream
        stream = nil
        os_unfair_lock_lock(&texLock)
        currentTexture = nil
        currentCVTex = nil
        os_unfair_lock_unlock(&texLock)
        if let active = active {
            Task {
                try? await active.stopCapture()
            }
        }
    }

    func latestTexture() -> MTLTexture? {
        os_unfair_lock_lock(&texLock)
        let tex = currentTexture
        os_unfair_lock_unlock(&texLock)
        return tex
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let cache = textureCache else { return }

        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil, .bgra8Unorm, w, h, 0, &cvTex
        )
        if status == kCVReturnSuccess, let cvTex = cvTex, let mtlTex = CVMetalTextureGetTexture(cvTex) {
            os_unfair_lock_lock(&texLock)
            self.currentCVTex = cvTex
            self.currentTexture = mtlTex
            os_unfair_lock_unlock(&texLock)
            CVMetalTextureCacheFlush(cache, 0)
        }
    }
}

// MARK: - Multi-Quad Metal + ScreenCaptureKit Renderer
private struct QuadPanel {
    let vertexBuffer: MTLBuffer
    let indexBuffer: MTLBuffer
    let indexCount: Int
    let modelMatrix: simd_float4x4
    let slot: CaptureSlot
}

final class StarVBridgeRenderer: NSObject, MTKViewDelegate, @unchecked Sendable {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let placeholderTexture: MTLTexture
    private var textureCache: CVMetalTextureCache?

    private var panelsLock = os_unfair_lock_s()
    private var panels: [QuadPanel] = []
    private var captureTask: Task<Void, Never>?

    private let imu: UDPQuaternionReceiver
    var targetScale: Float = 1.0
    private var currentScale: Float = 1.0

    init?(mtkView: MTKView, imu: UDPQuaternionReceiver) {
        guard let dev = mtkView.device, let queue = dev.makeCommandQueue() else { return nil }
        self.device = dev
        self.commandQueue = queue
        self.imu = imu

        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &textureCache)

        do {
            let lib = try dev.makeLibrary(source: metalShaderSource, options: nil)
            let vDesc = MTLVertexDescriptor()
            vDesc.attributes[0].format = .float3
            vDesc.attributes[0].offset = 0
            vDesc.attributes[0].bufferIndex = 0
            vDesc.attributes[1].format = .float2
            vDesc.attributes[1].offset = MemoryLayout<SIMD3<Float>>.stride
            vDesc.attributes[1].bufferIndex = 0
            vDesc.layouts[0].stride = MemoryLayout<Vertex>.stride

            let pDesc = MTLRenderPipelineDescriptor()
            pDesc.vertexFunction = lib.makeFunction(name: "vertex_main")
            pDesc.fragmentFunction = lib.makeFunction(name: "fragment_main")
            pDesc.vertexDescriptor = vDesc
            pDesc.colorAttachments[0].pixelFormat = mtkView.colorPixelFormat
            self.pipelineState = try dev.makeRenderPipelineState(descriptor: pDesc)
        } catch {
            print("Metal pipeline error: \(error)")
            return nil
        }

        self.placeholderTexture = Self.makePlaceholderTexture(device: dev, width: 320, height: 180)
        super.init()
    }

    private static func makePlaceholderTexture(device: MTLDevice, width: Int, height: Int) -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = .shaderRead
        let tex = device.makeTexture(descriptor: desc)!
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let border = x < 4 || x >= width - 4 || y < 4 || y >= height - 4
                if border {
                    pixels[idx + 0] = 220; pixels[idx + 1] = 170; pixels[idx + 2] = 40; pixels[idx + 3] = 255
                } else {
                    let grid = (x % 32 == 0) || (y % 32 == 0)
                    let v: UInt8 = grid ? 44 : 24
                    pixels[idx + 0] = v; pixels[idx + 1] = v; pixels[idx + 2] = v; pixels[idx + 3] = 255
                }
            }
        }
        tex.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: pixels, bytesPerRow: width * 4)
        return tex
    }

    func configurePanels(displays: [(displayID: CGDirectDisplayID, width: UInt32, height: UInt32, yawDeg: Float)]) {
        captureTask?.cancel()
        os_unfair_lock_lock(&panelsLock)
        let oldPanels = panels
        panels = []
        os_unfair_lock_unlock(&panelsLock)
        for p in oldPanels { p.slot.stop() }

        var newPanels: [QuadPanel] = []
        for (idx, item) in displays.enumerated() {
            let aspect = Float(item.width) / max(1.0, Float(item.height))
            let (verts, inds) = buildFlatQuad(
                aspect: aspect,
                height: ViewConfig.quadHeight,
                distance: ViewConfig.quadDistance
            )
            let vb = device.makeBuffer(bytes: verts, length: verts.count * MemoryLayout<Vertex>.stride, options: [])!
            let ib = device.makeBuffer(bytes: inds, length: inds.count * MemoryLayout<UInt16>.stride, options: [])!
            let model = rotationYMatrix(item.yawDeg * .pi / 180.0)
            let slot = CaptureSlot(displayID: item.displayID, index: idx, textureCache: textureCache)
            newPanels.append(QuadPanel(vertexBuffer: vb, indexBuffer: ib, indexCount: inds.count, modelMatrix: model, slot: slot))
        }

        os_unfair_lock_lock(&panelsLock)
        panels = newPanels
        os_unfair_lock_unlock(&panelsLock)

        captureTask = Task {
            let slots = newPanels.map { $0.slot }
            let targetIDs = Set(slots.map { $0.displayID })
            var matched: [CGDirectDisplayID: SCDisplay] = [:]

            for attempt in 1...16 {
                if Task.isCancelled { return }
                do {
                    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                    for d in content.displays where targetIDs.contains(d.displayID) {
                        matched[d.displayID] = d
                    }
                    if matched.count == targetIDs.count { break }
                    print("Waiting for \(targetIDs.count) virtual display(s) in SCShareableContent (found \(matched.count), attempt \(attempt))...")
                    try await Task.sleep(nanoseconds: 250_000_000)
                } catch {
                    fputs("ScreenCaptureKit error (grant Screen Recording permission in System Settings): \(error)\n", stderr)
                    return
                }
            }

            if Task.isCancelled { return }
            for slot in slots {
                guard let scDisp = matched[slot.displayID] else {
                    fputs("Virtual display \(slot.displayID) missing from SCShareableContent.\n", stderr)
                    continue
                }
                do {
                    try await slot.start(with: scDisp)
                } catch {
                    fputs("Failed to start SCStream for display \(slot.displayID): \(error)\n", stderr)
                }
            }
        }
    }

    func stopAll() {
        captureTask?.cancel()
        os_unfair_lock_lock(&panelsLock)
        let oldPanels = panels
        panels = []
        os_unfair_lock_unlock(&panelsLock)
        for p in oldPanels { p.slot.stop() }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let enc = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else { return }

        os_unfair_lock_lock(&panelsLock)
        let activePanels = panels
        os_unfair_lock_unlock(&panelsLock)

        currentScale += (targetScale - currentScale) * 0.18

        let aspect = Float(view.drawableSize.width / max(1, view.drawableSize.height))
        let proj = perspectiveMatrix(
            fovYRadians: ViewConfig.fovYDegrees * .pi / 180.0,
            aspect: aspect,
            nearZ: 0.1,
            farZ: 50.0
        )
        let viewRot = imu.viewMatrix()
        let scaleMat = simd_float4x4(diagonal: SIMD4<Float>(currentScale, currentScale, 1.0, 1.0))

        enc.setRenderPipelineState(pipelineState)
        for panel in activePanels {
            var mvp = proj * viewRot * scaleMat * panel.modelMatrix
            let tex = panel.slot.latestTexture() ?? placeholderTexture
            enc.setVertexBuffer(panel.vertexBuffer, offset: 0, index: 0)
            enc.setVertexBytes(&mvp, length: MemoryLayout<simd_float4x4>.stride, index: 1)
            enc.setFragmentTexture(tex, index: 0)
            enc.drawIndexedPrimitives(
                type: .triangle,
                indexCount: panel.indexCount,
                indexType: .uint16,
                indexBuffer: panel.indexBuffer,
                indexBufferOffset: 0
            )
        }

        enc.endEncoding()
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }
}

// MARK: - Carbon Global Hotkeys (No Accessibility Permission Needed)
private enum HotKeyAction: UInt32 {
    case recenter = 1
    case mode16x9 = 2
    case mode21x9 = 3
    case modeTriple = 4
}

private func hotKeyHandler(
    nextHandler: EventHandlerCallRef?,
    event: EventRef?,
    userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event = event, let userData = userData else { return OSStatus(eventNotHandledErr) }
    var hkID = EventHotKeyID()
    let err = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hkID
    )
    guard err == noErr else { return err }

    let appDel = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
    DispatchQueue.main.async {
        appDel.handleGlobalHotKey(id: hkID.id)
    }
    return noErr
}

// MARK: - Screen Selection & Virtual Display Helpers
final class KeyableWindow: NSWindow {
    var onKeyDown: ((NSEvent) -> Void)?
    var allowUnconstrainedFrame = false
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func keyDown(with event: NSEvent) {
        onKeyDown?(event)
    }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        return allowUnconstrainedFrame ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }
}

private func displayID(of screen: NSScreen) -> CGDirectDisplayID {
    let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
    return CGDirectDisplayID(num?.uint32Value ?? 0)
}

private let virtualDisplayNames: Set<String> = [
    "StarV 16:9", "StarV 21:9", "StarV Left", "StarV Center", "StarV Right"
]

private func isOwnVirtualDisplay(_ did: CGDirectDisplayID, screen: NSScreen?, excludingVirtualIDs: Set<CGDirectDisplayID>) -> Bool {
    if excludingVirtualIDs.contains(did) { return true }
    if CGDisplayVendorNumber(did) == 0x2A45 && CGDisplayModelNumber(did) == 0x5633 { return true }
    if let name = screen?.localizedName, virtualDisplayNames.contains(name) { return true }
    return false
}

@discardableResult
private func ensureExternalDisplaysUnmirrored(excludingVirtualIDs: Set<CGDirectDisplayID>) -> Bool {
    var count: UInt32 = 0
    CGGetOnlineDisplayList(0, nil, &count)
    guard count > 0 else { return false }
    var onlineIDs = [CGDirectDisplayID](repeating: 0, count: Int(count))
    CGGetOnlineDisplayList(count, &onlineIDs, &count)

    var toUnmirror: [CGDirectDisplayID] = []
    for did in onlineIDs.prefix(Int(count)) {
        if isOwnVirtualDisplay(did, screen: nil, excludingVirtualIDs: excludingVirtualIDs) { continue }
        if CGDisplayIsBuiltin(did) != 0 { continue }
        if CGDisplayIsInMirrorSet(did) != 0 && CGDisplayMirrorsDisplay(did) != kCGNullDirectDisplay {
            toUnmirror.append(did)
        }
    }
    guard !toUnmirror.isEmpty else { return false }

    var cfg: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&cfg) == .success, let cfg = cfg else { return false }
    for did in toUnmirror {
        CGConfigureDisplayMirrorOfDisplay(cfg, did, kCGNullDirectDisplay)
        print("Auto-unmirrored external glasses display id=\(did) to Extended mode")
    }
    CGCompleteDisplayConfiguration(cfg, .forSession)
    return true
}

private func findExternalGlassesScreen(
    excludingVirtualIDs: Set<CGDirectDisplayID>,
    preferredDisplayID: CGDirectDisplayID? = nil
) -> (screen: NSScreen, isExternal: Bool) {
    let screens = NSScreen.screens
    if let prefID = preferredDisplayID {
        if let match = screens.first(where: { displayID(of: $0) == prefID && !isOwnVirtualDisplay(prefID, screen: $0, excludingVirtualIDs: excludingVirtualIDs) }) {
            let isExt = CGDisplayIsBuiltin(prefID) == 0
            return (match, isExt)
        }
    }

    var candidates: [(NSScreen, CGDirectDisplayID)] = []
    for scr in screens {
        let did = displayID(of: scr)
        if isOwnVirtualDisplay(did, screen: scr, excludingVirtualIDs: excludingVirtualIDs) { continue }
        let isBuiltin = CGDisplayIsBuiltin(did) != 0
        let isMirror = CGDisplayIsInMirrorSet(did) != 0
        if !isBuiltin && !isMirror {
            candidates.append((scr, did))
        }
    }
    for (scr, _) in candidates {
        if ViewConfig.preferredExternalNames.contains(where: { scr.localizedName.localizedCaseInsensitiveContains($0) }) {
            return (scr, true)
        }
    }
    if let firstExternal = candidates.first {
        return (firstExternal.0, true)
    }
    if let builtin = screens.first(where: { CGDisplayIsBuiltin(displayID(of: $0)) != 0 }) {
        return (builtin, false)
    }
    return (screens[0], false)
}

private func findHostControlScreen(excludingVirtualIDs: Set<CGDirectDisplayID>, glassesScreen: NSScreen, isGlassesExternal: Bool) -> NSScreen {
    let glassesID = displayID(of: glassesScreen)
    for scr in NSScreen.screens {
        let did = displayID(of: scr)
        if isOwnVirtualDisplay(did, screen: scr, excludingVirtualIDs: excludingVirtualIDs) { continue }
        if CGDisplayIsBuiltin(did) != 0 { return scr }
    }
    for scr in NSScreen.screens {
        let did = displayID(of: scr)
        if isOwnVirtualDisplay(did, screen: scr, excludingVirtualIDs: excludingVirtualIDs) { continue }
        if !isGlassesExternal || did != glassesID { return scr }
    }
    return NSScreen.screens[0]
}

private func createVirtualDisplay(name: String, width: UInt32, height: UInt32, serial: UInt32) -> CGVirtualDisplay? {
    let desc = CGVirtualDisplayDescriptor()
    desc.name = name
    desc.maxPixelsWide = width
    desc.maxPixelsHigh = height
    desc.sizeInMillimeters = CGSize(width: Double(width) * 0.31, height: Double(height) * 0.31)
    desc.vendorID = 0x2A45
    desc.productID = 0x5633
    desc.serialNum = serial
    desc.queue = DispatchQueue.main

    guard let display = CGVirtualDisplay(descriptor: desc), display.displayID != 0 else {
        return nil
    }
    let mode = CGVirtualDisplayMode(width: width, height: height, refreshRate: ViewConfig.virtualRefreshHz)
    let settings = CGVirtualDisplaySettings()
    settings.hiDPI = 0
    settings.modes = [mode]
    guard display.apply(settings) else {
        return nil
    }
    return display
}

private func arrangeVirtualDisplaysSideBySide(_ displays: [(id: CGDirectDisplayID, width: UInt32)], excludingVirtualIDs: Set<CGDirectDisplayID>) {
    guard !displays.isEmpty else { return }

    var count: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &count)
    var activeIDs = [CGDirectDisplayID](repeating: 0, count: Int(count))
    CGGetActiveDisplayList(count, &activeIDs, &count)

    var maxPhysicalX: Int32 = 1920
    for did in activeIDs.prefix(Int(count)) where !isOwnVirtualDisplay(did, screen: nil, excludingVirtualIDs: excludingVirtualIDs) {
        let b = CGDisplayBounds(did)
        let rightEdge = Int32(b.maxX)
        if rightEdge > maxPhysicalX { maxPhysicalX = rightEdge }
    }

    var cfg: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&cfg) == .success, let cfg = cfg else { return }
    var cursorX = maxPhysicalX
    for d in displays {
        CGConfigureDisplayOrigin(cfg, d.id, cursorX, 0)
        cursorX += Int32(d.width)
    }
    CGCompleteDisplayConfiguration(cfg, .forSession)
}

// MARK: - StarVBridge Control Window
final class ControlPanelWindowController: NSWindowController {
    private weak var appDelegate: AppDelegate?

    private var imuDotView: NSView!
    private var imuStatusLabel: NSTextField!
    private var targetDisplayLabel: NSTextField!
    private var targetDisplayPopup: NSPopUpButton!
    private var relockButton: NSButton!
    private var permStatusLabel: NSTextField!
    private var permButton: NSButton!

    private var modeSegment: NSSegmentedControl!
    private var stabSegment: NSSegmentedControl!
    private var smoothnessSlider: NSSlider!
    private var smoothnessValueLabel: NSTextField!
    private var scaleSlider: NSSlider!
    private var scaleValueLabel: NSTextField!
    private var lockRollSwitch: NSSwitch!
    private var vehicleFollowSwitch: NSSwitch!

    init(appDelegate: AppDelegate, hostScreen: NSScreen) {
        self.appDelegate = appDelegate

        let winW: CGFloat = 410
        let winH: CGFloat = 532
        let sf = hostScreen.visibleFrame
        let origin = NSPoint(x: sf.midX - winW * 0.5, y: sf.midY - winH * 0.5)
        let win = NSWindow(
            contentRect: NSRect(origin: origin, size: NSSize(width: winW, height: winH)),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "StarVBridge"
        win.titlebarAppearsTransparent = true
        win.appearance = NSAppearance(named: .darkAqua)
        win.isReleasedWhenClosed = false
        win.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 1.0)

        super.init(window: win)
        buildUI(in: win)
    }

    required init?(coder: NSCoder) { nil }

    private func makeCard(frame: NSRect) -> NSBox {
        let box = NSBox(frame: frame)
        box.boxType = .custom
        box.cornerRadius = 10
        box.borderWidth = 1
        box.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.08)
        box.fillColor = NSColor(calibratedWhite: 0.16, alpha: 0.95)
        box.titlePosition = .noTitle
        return box
    }

    private func makeSectionTitle(_ text: String, frame: NSRect) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.frame = frame
        lbl.font = .systemFont(ofSize: 11, weight: .semibold)
        lbl.textColor = .secondaryLabelColor
        return lbl
    }

    private func buildUI(in win: NSWindow) {
        let root = NSView(frame: win.contentView!.bounds)
        root.autoresizingMask = [.width, .height]
        win.contentView = root

        // Status Card
        let statusCard = makeCard(frame: NSRect(x: 18, y: 362, width: 374, height: 130))
        root.addSubview(statusCard)

        imuDotView = NSView(frame: NSRect(x: 14, y: 102, width: 10, height: 10))
        imuDotView.wantsLayer = true
        imuDotView.layer?.cornerRadius = 5
        imuDotView.layer?.backgroundColor = NSColor.systemOrange.cgColor
        statusCard.addSubview(imuDotView)

        imuStatusLabel = NSTextField(labelWithString: "IMU：等待 UDP 127.0.0.1:29555...")
        imuStatusLabel.frame = NSRect(x: 32, y: 98, width: 326, height: 18)
        imuStatusLabel.font = .systemFont(ofSize: 12, weight: .medium)
        statusCard.addSubview(imuStatusLabel)

        targetDisplayLabel = NSTextField(labelWithString: "輸出螢幕：偵測中...")
        targetDisplayLabel.frame = NSRect(x: 14, y: 70, width: 346, height: 18)
        targetDisplayLabel.font = .systemFont(ofSize: 11, weight: .medium)
        statusCard.addSubview(targetDisplayLabel)

        targetDisplayPopup = NSPopUpButton(frame: NSRect(x: 14, y: 38, width: 252, height: 24), pullsDown: false)
        targetDisplayPopup.controlSize = .small
        targetDisplayPopup.target = self
        targetDisplayPopup.action = #selector(onTargetDisplayChanged(_:))
        statusCard.addSubview(targetDisplayPopup)

        relockButton = NSButton(title: "重鎖眼鏡", target: self, action: #selector(onRelockTap))
        relockButton.frame = NSRect(x: 274, y: 38, width: 86, height: 24)
        relockButton.bezelStyle = .rounded
        relockButton.controlSize = .small
        statusCard.addSubview(relockButton)

        permStatusLabel = NSTextField(labelWithString: "螢幕錄製權限：檢查中")
        permStatusLabel.frame = NSRect(x: 14, y: 10, width: 230, height: 18)
        permStatusLabel.font = .systemFont(ofSize: 11)
        permStatusLabel.textColor = .secondaryLabelColor
        statusCard.addSubview(permStatusLabel)

        permButton = NSButton(title: "前往授權", target: self, action: #selector(onPermissionTap))
        permButton.frame = NSRect(x: 274, y: 6, width: 86, height: 24)
        permButton.bezelStyle = .rounded
        permButton.controlSize = .small
        statusCard.addSubview(permButton)

        // Display Mode Card
        root.addSubview(makeSectionTitle("虛擬螢幕模式 (Screen Mode)", frame: NSRect(x: 22, y: 334, width: 300, height: 16)))
        let modeCard = makeCard(frame: NSRect(x: 18, y: 274, width: 374, height: 54))
        root.addSubview(modeCard)

        modeSegment = NSSegmentedControl(
            labels: DisplayMode.allCases.map { $0.shortTitle },
            trackingMode: .selectOne,
            target: self,
            action: #selector(onModeChanged(_:))
        )
        modeSegment.frame = NSRect(x: 12, y: 12, width: 350, height: 30)
        modeSegment.selectedSegment = 0
        modeCard.addSubview(modeSegment)

        // Anti-Motion-Sickness Card
        root.addSubview(makeSectionTitle("防暈車浪與平順度 (Comfort & Stabilization)", frame: NSRect(x: 22, y: 246, width: 350, height: 16)))
        let comfortCard = makeCard(frame: NSRect(x: 18, y: 122, width: 374, height: 118))
        root.addSubview(comfortCard)

        stabSegment = NSSegmentedControl(
            labels: StabilizationMode.allCases.map { $0.title },
            trackingMode: .selectOne,
            target: self,
            action: #selector(onStabChanged(_:))
        )
        stabSegment.frame = NSRect(x: 12, y: 78, width: 350, height: 28)
        stabSegment.selectedSegment = StabilizationMode.smooth.rawValue
        comfortCard.addSubview(stabSegment)

        let smTitle = NSTextField(labelWithString: "過渡平滑度")
        smTitle.frame = NSRect(x: 14, y: 46, width: 82, height: 18)
        smTitle.font = .systemFont(ofSize: 12)
        comfortCard.addSubview(smTitle)

        smoothnessSlider = NSSlider(value: 0.55, minValue: 0.0, maxValue: 1.0, target: self, action: #selector(onSmoothnessChanged(_:)))
        smoothnessSlider.frame = NSRect(x: 100, y: 44, width: 204, height: 22)
        comfortCard.addSubview(smoothnessSlider)

        smoothnessValueLabel = NSTextField(labelWithString: "55%")
        smoothnessValueLabel.frame = NSRect(x: 312, y: 46, width: 48, height: 18)
        smoothnessValueLabel.alignment = .right
        smoothnessValueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        comfortCard.addSubview(smoothnessValueLabel)

        let rollLbl = NSTextField(labelWithString: "鎖定水平線")
        rollLbl.frame = NSRect(x: 14, y: 12, width: 76, height: 18)
        rollLbl.font = .systemFont(ofSize: 11)
        comfortCard.addSubview(rollLbl)

        lockRollSwitch = NSSwitch(frame: NSRect(x: 86, y: 8, width: 38, height: 24))
        lockRollSwitch.controlSize = .small
        lockRollSwitch.target = self
        lockRollSwitch.action = #selector(onRollSwitchChanged(_:))
        comfortCard.addSubview(lockRollSwitch)

        let followLbl = NSTextField(labelWithString: "行車緩慢跟隨")
        followLbl.frame = NSRect(x: 196, y: 12, width: 90, height: 18)
        followLbl.font = .systemFont(ofSize: 11)
        comfortCard.addSubview(followLbl)

        vehicleFollowSwitch = NSSwitch(frame: NSRect(x: 288, y: 8, width: 38, height: 24))
        vehicleFollowSwitch.controlSize = .small
        vehicleFollowSwitch.target = self
        vehicleFollowSwitch.action = #selector(onFollowSwitchChanged(_:))
        comfortCard.addSubview(vehicleFollowSwitch)

        // Screen Size Card
        let scaleCard = makeCard(frame: NSRect(x: 18, y: 66, width: 374, height: 46))
        root.addSubview(scaleCard)

        let szTitle = NSTextField(labelWithString: "畫面縮放")
        szTitle.frame = NSRect(x: 14, y: 14, width: 82, height: 18)
        szTitle.font = .systemFont(ofSize: 12)
        scaleCard.addSubview(szTitle)

        scaleSlider = NSSlider(value: 1.0, minValue: 0.6, maxValue: 1.6, target: self, action: #selector(onScaleChanged(_:)))
        scaleSlider.frame = NSRect(x: 100, y: 12, width: 204, height: 22)
        scaleCard.addSubview(scaleSlider)

        scaleValueLabel = NSTextField(labelWithString: "1.00x")
        scaleValueLabel.frame = NSRect(x: 312, y: 14, width: 48, height: 18)
        scaleValueLabel.alignment = .right
        scaleValueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        scaleCard.addSubview(scaleValueLabel)

        // Bottom Actions
        let recBtn = NSButton(title: "置中畫面 (Ctrl+Opt+R)", target: self, action: #selector(onRecenterTap))
        recBtn.frame = NSRect(x: 18, y: 18, width: 246, height: 34)
        recBtn.bezelStyle = .rounded
        recBtn.keyEquivalent = "\r"
        root.addSubview(recBtn)

        let quitBtn = NSButton(title: "退出程式", target: self, action: #selector(onQuitTap))
        quitBtn.frame = NSRect(x: 274, y: 18, width: 118, height: 34)
        quitBtn.bezelStyle = .rounded
        root.addSubview(quitBtn)
    }

    func syncState(
        mode: DisplayMode,
        stabMode: StabilizationMode,
        smoothness: Float,
        lockRoll: Bool,
        yawFollow: Bool,
        scale: Float,
        imuActive: Bool,
        screenPermGranted: Bool,
        targetScreenName: String,
        targetScreenSize: CGSize,
        isExternalLocked: Bool,
        selectedDisplayID: CGDirectDisplayID?,
        availableScreens: [(id: CGDirectDisplayID, title: String)]
    ) {
        if let idx = DisplayMode.allCases.firstIndex(of: mode) {
            modeSegment.selectedSegment = idx
        }
        stabSegment.selectedSegment = stabMode.rawValue
        smoothnessSlider.floatValue = smoothness
        smoothnessValueLabel.stringValue = "\(Int(round(smoothness * 100)))%"
        lockRollSwitch.state = lockRoll ? .on : .off
        vehicleFollowSwitch.state = yawFollow ? .on : .off
        scaleSlider.floatValue = scale
        scaleValueLabel.stringValue = String(format: "%.2fx", scale)

        if imuActive {
            imuDotView.layer?.backgroundColor = NSColor.systemGreen.cgColor
            imuStatusLabel.stringValue = "IMU：已連接 · 3DoF 運作正常"
        } else {
            imuDotView.layer?.backgroundColor = NSColor.systemOrange.cgColor
            imuStatusLabel.stringValue = "IMU：等待 UDP 127.0.0.1:29555..."
        }

        let w = Int(targetScreenSize.width)
        let h = Int(targetScreenSize.height)
        if isExternalLocked {
            targetDisplayLabel.stringValue = "輸出螢幕：已鎖定「\(targetScreenName)」(\(w)×\(h))"
            targetDisplayLabel.textColor = .systemGreen
        } else {
            targetDisplayLabel.stringValue = "輸出螢幕：未偵測到眼鏡（目前為視窗預覽）"
            targetDisplayLabel.textColor = .systemOrange
        }

        let desiredTag = Int(selectedDisplayID ?? 0)
        let currentTags = targetDisplayPopup.itemArray.map { $0.tag }
        let expectedTags = [0] + availableScreens.map { Int($0.id) }
        if currentTags != expectedTags {
            targetDisplayPopup.removeAllItems()
            let autoItem = NSMenuItem(title: "自動鎖定 StarV View", action: nil, keyEquivalent: "")
            autoItem.tag = 0
            targetDisplayPopup.menu?.addItem(autoItem)
            for scr in availableScreens {
                let item = NSMenuItem(title: scr.title, action: nil, keyEquivalent: "")
                item.tag = Int(scr.id)
                targetDisplayPopup.menu?.addItem(item)
            }
        }
        if targetDisplayPopup.selectedTag() != desiredTag {
            targetDisplayPopup.selectItem(withTag: desiredTag)
        }

        if screenPermGranted {
            permStatusLabel.stringValue = "螢幕錄製權限：已授權"
            permStatusLabel.textColor = .systemGreen
            permButton.isHidden = true
        } else {
            permStatusLabel.stringValue = "螢幕錄製權限：未授權（需授權先睇到桌面）"
            permStatusLabel.textColor = .systemOrange
            permButton.isHidden = false
        }
    }

    @objc private func onTargetDisplayChanged(_ sender: NSPopUpButton) {
        let tag = sender.selectedTag()
        appDelegate?.selectTargetDisplay(tag == 0 ? nil : CGDirectDisplayID(tag))
    }

    @objc private func onRelockTap() {
        appDelegate?.relockGlassesDisplay()
    }

    @objc private func onModeChanged(_ sender: NSSegmentedControl) {
        let idx = sender.selectedSegment
        guard idx >= 0 && idx < DisplayMode.allCases.count else { return }
        appDelegate?.switchDisplayMode(DisplayMode.allCases[idx])
    }

    @objc private func onStabChanged(_ sender: NSSegmentedControl) {
        guard let mode = StabilizationMode(rawValue: sender.selectedSegment) else { return }
        appDelegate?.applyStabilizationMode(mode)
    }

    @objc private func onSmoothnessChanged(_ sender: NSSlider) {
        appDelegate?.setSmoothness(sender.floatValue)
    }

    @objc private func onRollSwitchChanged(_ sender: NSSwitch) {
        appDelegate?.setLockHorizonRoll(sender.state == .on)
    }

    @objc private func onFollowSwitchChanged(_ sender: NSSwitch) {
        appDelegate?.setVehicleYawFollow(sender.state == .on)
    }

    @objc private func onScaleChanged(_ sender: NSSlider) {
        appDelegate?.setScreenScale(sender.floatValue)
    }

    @objc private func onRecenterTap() {
        appDelegate?.recenterYaw()
    }

    @objc private func onPermissionTap() {
        appDelegate?.requestScreenRecordingPermission(promptUser: true)
    }

    @objc private func onQuitTap() {
        NSApp.terminate(nil)
    }
}

// MARK: - AppDelegate
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: KeyableWindow!
    private var renderer: StarVBridgeRenderer!
    private var controlPanel: ControlPanelWindowController?
    private var virtualDisplays: [CGVirtualDisplay] = []
    private var currentMode: DisplayMode = .single16x9
    private var statusItem: NSStatusItem?
    private var modeMenuItems: [DisplayMode: NSMenuItem] = [:]
    private var permissionMenuItem: NSMenuItem?
    private var statusTimer: Timer?
    private var selectedTargetDisplayID: CGDirectDisplayID?
    private var currentLockedScreenName: String = ""
    private var currentLockedScreenSize: CGSize = .zero
    private var currentIsExternalLocked: Bool = false

    private let imu = UDPQuaternionReceiver(port: IMUMapping.udpPort)
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var eventHandlerRef: EventHandlerRef?

    private func buildMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "StarV"
        let menu = NSMenu()

        let showPanelItem = NSMenuItem(title: "顯示控制面板", action: #selector(onShowControlPanel(_:)), keyEquivalent: "")
        showPanelItem.target = self
        menu.addItem(showPanelItem)
        menu.addItem(.separator())

        for mode in DisplayMode.allCases {
            let mItem = NSMenuItem(title: mode.title, action: #selector(onSelectMode(_:)), keyEquivalent: "\(mode.rawValue)")
            mItem.tag = mode.rawValue
            mItem.target = self
            menu.addItem(mItem)
            modeMenuItems[mode] = mItem
        }

        menu.addItem(.separator())

        let recItem = NSMenuItem(title: "置中畫面 (Ctrl+Opt+R)", action: #selector(onRecenter(_:)), keyEquivalent: "r")
        recItem.target = self
        menu.addItem(recItem)

        let permTitle = CGPreflightScreenCaptureAccess()
            ? "螢幕錄製權限：已授權"
            : "授與螢幕錄製權限..."
        let pItem = NSMenuItem(title: permTitle, action: #selector(onRequestScreenPermission(_:)), keyEquivalent: "")
        pItem.target = self
        menu.addItem(pItem)
        permissionMenuItem = pItem

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出", action: #selector(onQuit(_:)), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        statusItem = item
    }

    @objc private func onShowControlPanel(_ sender: Any?) {
        controlPanel?.showWindow(nil)
        controlPanel?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func onSelectMode(_ sender: NSMenuItem) {
        if let mode = DisplayMode(rawValue: sender.tag) {
            switchDisplayMode(mode)
        }
    }

    @objc private func onRecenter(_ sender: Any?) {
        recenterYaw()
    }

    @objc private func onRequestScreenPermission(_ sender: Any?) {
        requestScreenRecordingPermission(promptUser: true)
    }

    @objc private func onQuit(_ sender: Any?) {
        NSApp.terminate(nil)
    }

    func recenterYaw() {
        imu.recenterYaw()
    }

    func applyStabilizationMode(_ mode: StabilizationMode) {
        imu.stabilizationMode = mode
        switch mode {
        case .standard:
            imu.smoothness = 0.25
            imu.lockHorizonRoll = false
            imu.vehicleYawFollow = false
        case .smooth:
            imu.smoothness = 0.55
            imu.lockHorizonRoll = false
            imu.vehicleYawFollow = false
        case .vehicle:
            imu.smoothness = 0.72
            imu.lockHorizonRoll = true
            imu.vehicleYawFollow = true
        }
        syncPanelUI()
    }

    func setSmoothness(_ value: Float) {
        imu.smoothness = value
        syncPanelUI()
    }

    func setLockHorizonRoll(_ enabled: Bool) {
        imu.lockHorizonRoll = enabled
        syncPanelUI()
    }

    func setVehicleYawFollow(_ enabled: Bool) {
        imu.vehicleYawFollow = enabled
        syncPanelUI()
    }

    func setScreenScale(_ scale: Float) {
        renderer.targetScale = max(0.6, min(1.6, scale))
        syncPanelUI()
    }

    private func syncPanelUI() {
        let vIDs = Set(virtualDisplays.map { $0.displayID })
        var avail: [(id: CGDirectDisplayID, title: String)] = []
        for scr in NSScreen.screens {
            let did = displayID(of: scr)
            if isOwnVirtualDisplay(did, screen: scr, excludingVirtualIDs: vIDs) { continue }
            let kind = (CGDisplayIsBuiltin(did) != 0) ? "內建" : "外接"
            let w = Int(scr.frame.width)
            let h = Int(scr.frame.height)
            avail.append((did, "\(scr.localizedName) (\(w)×\(h) · \(kind))"))
        }
        controlPanel?.syncState(
            mode: currentMode,
            stabMode: imu.stabilizationMode,
            smoothness: imu.smoothness,
            lockRoll: imu.lockHorizonRoll,
            yawFollow: imu.vehicleYawFollow,
            scale: renderer.targetScale,
            imuActive: imu.isReceiving,
            screenPermGranted: CGPreflightScreenCaptureAccess(),
            targetScreenName: currentLockedScreenName,
            targetScreenSize: currentLockedScreenSize,
            isExternalLocked: currentIsExternalLocked,
            selectedDisplayID: selectedTargetDisplayID,
            availableScreens: avail
        )
    }

    func selectTargetDisplay(_ displayID: CGDirectDisplayID?) {
        selectedTargetDisplayID = displayID
        updateGlassesWindowPlacement()
        syncPanelUI()
    }

    func relockGlassesDisplay() {
        updateGlassesWindowPlacement()
        syncPanelUI()
    }

    private func updateGlassesWindowPlacement() {
        let vIDs = Set(virtualDisplays.map { $0.displayID })
        if ensureExternalDisplaysUnmirrored(excludingVirtualIDs: vIDs) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.applyGlassesWindowFrame()
            }
            return
        }
        applyGlassesWindowFrame()
    }

    private func applyGlassesWindowFrame() {
        guard window != nil else { return }
        let vIDs = Set(virtualDisplays.map { $0.displayID })
        let (scr, isExternal) = findExternalGlassesScreen(excludingVirtualIDs: vIDs, preferredDisplayID: selectedTargetDisplayID)
        currentLockedScreenName = scr.localizedName
        currentLockedScreenSize = scr.frame.size
        currentIsExternalLocked = isExternal

        if isExternal {
            window.allowUnconstrainedFrame = true
            if window.styleMask != [.borderless] {
                window.styleMask = [.borderless]
            }
            window.level = .screenSaver
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.setFrame(scr.frame, display: true)
            window.orderFrontRegardless()
        } else {
            window.allowUnconstrainedFrame = false
            window.level = .normal
            window.collectionBehavior = []
            if window.styleMask == [.borderless] {
                window.styleMask = [.titled, .closable, .resizable]
                window.setFrame(NSRect(x: 80, y: 120, width: 800, height: 450), display: true)
            }
            window.title = "StarV 3DoF 預覽 (未偵測到眼鏡)"
        }
        print("Glasses window placement -> \"\(scr.localizedName)\" external=\(isExternal) frame=\(scr.frame)")
    }

    func requestScreenRecordingPermission(promptUser: Bool) {
        if CGPreflightScreenCaptureAccess() {
            permissionMenuItem?.title = "螢幕錄製權限：已授權"
            syncPanelUI()
            return
        }
        permissionMenuItem?.title = "⚠ 授與螢幕錄製權限..."
        _ = CGRequestScreenCaptureAccess()

        guard promptUser else { return }
        let alert = NSAlert()
        alert.messageText = "需要「螢幕錄製」權限 (Screen Recording)"
        alert.informativeText = "請喺「系統設定 → 隱私權與安全性 → 螢幕與系統音訊錄製」開啟 StarVBridge (Step3_StarVBridge) 權限，然後重新啟動程式。"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "打開系統設定")
        alert.addButton(withTitle: "稍後再試")
        if alert.runModal() == .alertFirstButtonReturn {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
        syncPanelUI()
    }

    func switchDisplayMode(_ mode: DisplayMode) {
        currentMode = mode
        for (m, item) in modeMenuItems {
            item.state = (m == mode) ? .on : .off
        }

        renderer.stopAll()
        virtualDisplays.removeAll()

        let specs = mode.screenSpecs
        var created: [(displayID: CGDirectDisplayID, width: UInt32, height: UInt32, yawDeg: Float)] = []
        for (idx, spec) in specs.enumerated() {
            guard let vd = createVirtualDisplay(
                name: spec.name,
                width: spec.width,
                height: spec.height,
                serial: UInt32(idx + 1)
            ) else {
                fputs("Failed to create virtual display \(spec.name) (\(spec.width)x\(spec.height))\n", stderr)
                continue
            }
            virtualDisplays.append(vd)
            created.append((vd.displayID, spec.width, spec.height, spec.yawDeg))
            print("Created virtual display [\(idx)] id=\(vd.displayID) \(spec.width)x\(spec.height)@60Hz yaw=\(spec.yawDeg)°")
        }

        let virtualIDs = Set(created.map { $0.displayID })
        updateGlassesWindowPlacement()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self = self else { return }
            arrangeVirtualDisplaysSideBySide(
                created.map { ($0.displayID, $0.width) },
                excludingVirtualIDs: virtualIDs
            )
            self.applyGlassesWindowFrame()
            self.renderer.configurePanels(displays: created)
            self.syncPanelUI()
        }
        syncPanelUI()
        print("Switched to mode: \(mode.title)")
    }

    private func registerGlobalHotKeys() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            hotKeyHandler,
            1,
            &eventType,
            userData,
            &eventHandlerRef
        )
        guard installStatus == noErr else {
            fputs("InstallEventHandler failed: \(installStatus)\n", stderr)
            return
        }

        let bindings: [(HotKeyAction, Int)] = [
            (.recenter,   kVK_ANSI_R),
            (.mode16x9,   kVK_ANSI_1),
            (.mode21x9,   kVK_ANSI_2),
            (.modeTriple, kVK_ANSI_3),
        ]
        for (action, keyCode) in bindings {
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: 0x53545652, id: action.rawValue)
            let status = RegisterEventHotKey(
                UInt32(keyCode),
                UInt32(controlKey | optionKey),
                hkID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref = ref {
                hotKeyRefs.append(ref)
            }
        }
        print("Global Hotkeys: [Ctrl+Opt+R] Yaw Recenter | [Ctrl+Opt+1..3] 16:9 / 21:9 / 16:9x3")
    }

    func handleGlobalHotKey(id: UInt32) {
        guard let action = HotKeyAction(rawValue: id) else { return }
        switch action {
        case .recenter:   recenterYaw()
        case .mode16x9:   switchDisplayMode(.single16x9)
        case .mode21x9:   switchDisplayMode(.single21x9)
        case .modeTriple: switchDisplayMode(.triple16x9)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        ensureExternalDisplaysUnmirrored(excludingVirtualIDs: [])
        let (targetScreen, isExternal) = findExternalGlassesScreen(excludingVirtualIDs: [])
        print("Target glasses screen: \"\(targetScreen.localizedName)\" external=\(isExternal) frame=\(targetScreen.frame)")

        let rect = isExternal
            ? NSRect(origin: .zero, size: targetScreen.frame.size)
            : NSRect(x: 80, y: 120, width: 800, height: 450)
        let style: NSWindow.StyleMask = isExternal
            ? [.borderless]
            : [.titled, .closable, .resizable]

        window = KeyableWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false, screen: targetScreen)
        window.allowUnconstrainedFrame = isExternal
        window.backgroundColor = .black

        guard let mtlDev = MTLCreateSystemDefaultDevice() else {
            fputs("Metal device not available\n", stderr)
            NSApp.terminate(nil)
            return
        }

        let mtkView = MTKView(frame: window.contentView!.bounds, device: mtlDev)
        mtkView.autoresizingMask = [.width, .height]
        mtkView.clearColor = MTLClearColor(red: 0.02, green: 0.02, blue: 0.03, alpha: 1.0)
        mtkView.preferredFramesPerSecond = 60

        guard let spaceRenderer = StarVBridgeRenderer(mtkView: mtkView, imu: imu) else {
            NSApp.terminate(nil)
            return
        }
        renderer = spaceRenderer
        mtkView.delegate = renderer
        window.contentView = mtkView
        applyGlassesWindowFrame()

        window.onKeyDown = { [weak self] event in
            guard let self = self else { return }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case " ", "r":
                self.recenterYaw()
            case "1":
                self.switchDisplayMode(.single16x9)
            case "2":
                self.switchDisplayMode(.single21x9)
            case "3":
                self.switchDisplayMode(.triple16x9)
            case "=", "+":
                self.setScreenScale(self.renderer.targetScale + 0.1)
            case "-", "_":
                self.setScreenScale(self.renderer.targetScale - 0.1)
            case "q", "\u{1b}":
                NSApp.terminate(nil)
            default:
                break
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.updateGlassesWindowPlacement()
            self.syncPanelUI()
        }

        let hostScreen = findHostControlScreen(excludingVirtualIDs: [], glassesScreen: targetScreen, isGlassesExternal: isExternal)
        let panel = ControlPanelWindowController(appDelegate: self, hostScreen: hostScreen)
        self.controlPanel = panel
        panel.showWindow(nil)
        panel.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        buildMenuBar()
        applyStabilizationMode(.smooth)
        registerGlobalHotKeys()
        imu.start()
        requestScreenRecordingPermission(promptUser: true)
        switchDisplayMode(.single16x9)

        statusTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            self?.syncPanelUI()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        onShowControlPanel(nil)
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        statusTimer?.invalidate()
        for hk in hotKeyRefs { UnregisterEventHotKey(hk) }
        hotKeyRefs.removeAll()
        if let eh = eventHandlerRef { RemoveEventHandler(eh) }
        imu.stop()
        renderer.stopAll()
        virtualDisplays.removeAll()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
