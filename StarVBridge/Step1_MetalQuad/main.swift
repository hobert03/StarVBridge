import Cocoa
import Metal
import MetalKit
import CoreGraphics
import simd
import Darwin
import os

// MARK: - IMU Axis Mapping Constants
// Input from mac_starv_imu.py: UDP 127.0.0.1:29555, little-endian 4x float32 (w, x, y, z).
// Camera coordinate system in Metal: +X = right, +Y = up, -Z = forward.
// Change axis index (0 = imu.x, 1 = imu.y, 2 = imu.z) or sign (+1 / -1) to tune mounting orientation.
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

// MARK: - Quad & Projection Constants
// StarV View optical horizontal FOV from libmonado-service.so (mm_hmd_view_create): 0.759218 rad = 43.5 deg
// Matching 16:9 vertical FOV: 2 * atan(tan(43.5 deg / 2) * 9 / 16) = 25.297 deg (for 1:1 spatial lock)
enum ViewConfig {
    static let fovYDegrees: Float = 25.297
    static let quadHeight: Float = 1.0
    static let quadAspect: Float = 16.0 / 9.0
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
                              texture2d<float> quadTex [[texture(0)]]) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    return quadTex.sample(s, in.texCoord);
}
"""

// MARK: - Math & Geometry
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

private struct Vertex {
    var position: SIMD3<Float>
    var texCoord: SIMD2<Float>
}

private func buildFlatQuad(aspect: Float, height: Float, distance: Float) -> ([Vertex], [UInt16]) {
    let halfH = height * 0.5
    let halfW = halfH * aspect
    let z = -distance
    let vertices = [
        Vertex(position: SIMD3<Float>(-halfW,  halfH, z), texCoord: SIMD2<Float>(0, 0)), // Top-Left
        Vertex(position: SIMD3<Float>( halfW,  halfH, z), texCoord: SIMD2<Float>(1, 0)), // Top-Right
        Vertex(position: SIMD3<Float>(-halfW, -halfH, z), texCoord: SIMD2<Float>(0, 1)), // Bottom-Left
        Vertex(position: SIMD3<Float>( halfW, -halfH, z), texCoord: SIMD2<Float>(1, 1)), // Bottom-Right
    ]
    let indices: [UInt16] = [0, 2, 1, 1, 2, 3]
    return (vertices, indices)
}

// MARK: - UDP Quaternion Receiver
final class UDPQuaternionReceiver: @unchecked Sendable {
    private var lock = os_unfair_lock_s()
    private var latestCameraQuat = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var yawCenterQuat = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var hasReceived = false
    private var running = true
    private let port: UInt16
    private var sockFD: Int32 = -1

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
                    // Little-endian (w, x, y, z)
                    let rawQ = simd_normalize(simd_quatf(ix: buf[1], iy: buf[2], iz: buf[3], r: buf[0]))
                    let camQ = Self.mapIMUToCamera(rawQ)
                    os_unfair_lock_lock(&self.lock)
                    self.latestCameraQuat = camQ
                    if !self.hasReceived {
                        self.yawCenterQuat = Self.extractYawQuat(camQ)
                        self.hasReceived = true
                        print("Received first IMU quaternion -> initial yaw centered")
                    }
                    os_unfair_lock_unlock(&self.lock)
                } else if n < 0 {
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
        yawCenterQuat = Self.extractYawQuat(latestCameraQuat)
        os_unfair_lock_unlock(&lock)
        print("Yaw recentered")
    }

    func viewMatrix() -> simd_float4x4 {
        os_unfair_lock_lock(&lock)
        let qRel = simd_inverse(yawCenterQuat) * latestCameraQuat
        os_unfair_lock_unlock(&lock)
        let qView = IMUMapping.invertCameraRotation ? simd_inverse(qRel) : qRel
        return simd_matrix4x4(qView)
    }
}

// MARK: - Metal Checkerboard Quad Renderer
final class CheckerboardQuadRenderer: NSObject, MTKViewDelegate {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let vertexBuffer: MTLBuffer
    private let indexBuffer: MTLBuffer
    private let indexCount: Int
    private let checkerTexture: MTLTexture
    private let imu: UDPQuaternionReceiver

    init?(mtkView: MTKView, imu: UDPQuaternionReceiver) {
        guard let dev = mtkView.device, let queue = dev.makeCommandQueue() else { return nil }
        self.device = dev
        self.commandQueue = queue
        self.imu = imu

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

        let (verts, inds) = buildFlatQuad(
            aspect: ViewConfig.quadAspect,
            height: ViewConfig.quadHeight,
            distance: ViewConfig.quadDistance
        )
        self.indexCount = inds.count
        self.vertexBuffer = dev.makeBuffer(bytes: verts, length: verts.count * MemoryLayout<Vertex>.stride, options: [])!
        self.indexBuffer = dev.makeBuffer(bytes: inds, length: inds.count * MemoryLayout<UInt16>.stride, options: [])!
        self.checkerTexture = Self.makeCheckerboardTexture(device: dev, width: 1280, height: 720, tileSize: 80)

        super.init()
    }

    private static func makeCheckerboardTexture(device: MTLDevice, width: Int, height: Int, tileSize: Int) -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = .shaderRead
        let tex = device.makeTexture(descriptor: desc)!

        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let border = 12
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let isBorder = x < border || x >= width - border || y < border || y >= height - border
                let isCrosshair = (abs(x - width / 2) <= 2 && abs(y - height / 2) <= 32) ||
                                  (abs(y - height / 2) <= 2 && abs(x - width / 2) <= 32)
                if isBorder {
                    // Cyan border (BGRA)
                    pixels[idx + 0] = 255
                    pixels[idx + 1] = 210
                    pixels[idx + 2] = 40
                    pixels[idx + 3] = 255
                } else if isCrosshair {
                    // Red center crosshair (BGRA)
                    pixels[idx + 0] = 60
                    pixels[idx + 1] = 60
                    pixels[idx + 2] = 240
                    pixels[idx + 3] = 255
                } else {
                    let isLight = ((x / tileSize) + (y / tileSize)) % 2 == 0
                    let v: UInt8 = isLight ? 220 : 48
                    pixels[idx + 0] = v
                    pixels[idx + 1] = v
                    pixels[idx + 2] = v
                    pixels[idx + 3] = 255
                }
            }
        }
        tex.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: pixels,
            bytesPerRow: width * 4
        )
        return tex
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let enc = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else { return }

        let aspect = Float(view.drawableSize.width / max(1, view.drawableSize.height))
        let proj = perspectiveMatrix(
            fovYRadians: ViewConfig.fovYDegrees * .pi / 180.0,
            aspect: aspect,
            nearZ: 0.1,
            farZ: 50.0
        )
        var mvp = proj * imu.viewMatrix()

        enc.setRenderPipelineState(pipelineState)
        enc.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        enc.setVertexBytes(&mvp, length: MemoryLayout<simd_float4x4>.stride, index: 1)
        enc.setFragmentTexture(checkerTexture, index: 0)
        enc.drawIndexedPrimitives(
            type: .triangle,
            indexCount: indexCount,
            indexType: .uint16,
            indexBuffer: indexBuffer,
            indexBufferOffset: 0
        )
        enc.endEncoding()
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }
}

// MARK: - Window & AppDelegate
final class KeyableWindow: NSWindow {
    var onKeyDown: ((NSEvent) -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func keyDown(with event: NSEvent) {
        onKeyDown?(event)
    }
}

private func findExternalGlassesScreen() -> (screen: NSScreen, isExternal: Bool) {
    let screens = NSScreen.screens
    var candidates: [(NSScreen, CGDirectDisplayID)] = []
    for scr in screens {
        let num = scr.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        let did = CGDirectDisplayID(num?.uint32Value ?? 0)
        let isBuiltin = CGDisplayIsBuiltin(did) != 0
        let isMirror = CGDisplayIsInMirrorSet(did) != 0
        print("NSScreen id=\(did) name=\"\(scr.localizedName)\" frame=\(scr.frame) builtin=\(isBuiltin) mirror=\(isMirror)")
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
    return (screens[0], false)
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: KeyableWindow!
    private var renderer: CheckerboardQuadRenderer!
    private let imu = UDPQuaternionReceiver(port: IMUMapping.udpPort)

    func applicationDidFinishLaunching(_ notification: Notification) {
        let (targetScreen, isExternal) = findExternalGlassesScreen()
        print("Target screen: \"\(targetScreen.localizedName)\" external=\(isExternal) frame=\(targetScreen.frame)")

        let rect = isExternal
            ? NSRect(origin: .zero, size: targetScreen.frame.size)
            : NSRect(x: 160, y: 160, width: 1280, height: 720)
        let style: NSWindow.StyleMask = isExternal
            ? [.borderless]
            : [.titled, .closable, .resizable]

        window = KeyableWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false, screen: targetScreen)
        if isExternal {
            window.setFrame(targetScreen.frame, display: true)
            window.level = .screenSaver
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        }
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

        guard let quadRenderer = CheckerboardQuadRenderer(mtkView: mtkView, imu: imu) else {
            NSApp.terminate(nil)
            return
        }
        renderer = quadRenderer
        mtkView.delegate = renderer
        window.contentView = mtkView
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        window.onKeyDown = { [weak self] event in
            guard let self = self else { return }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case " ", "r":
                self.imu.recenterYaw()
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
            let (scr, ext) = findExternalGlassesScreen()
            if ext {
                self.window.setFrame(scr.frame, display: true)
            }
        }

        imu.start()
        print("Step 1 running. Controls (when window focused): [R/Space] Yaw Recenter | [Q/Esc] Quit")
    }

    func applicationWillTerminate(_ notification: Notification) {
        imu.stop()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
