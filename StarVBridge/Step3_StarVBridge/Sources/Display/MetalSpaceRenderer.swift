import Cocoa
import Metal
import MetalKit
import CoreGraphics
import CoreVideo
import QuartzCore
import ScreenCaptureKit
import simd
import os

// MARK: - Metal Shaders (Curved Cinema Geometry + RayNeo SDF Rounded Corners + Non-Black HDR600 + TPDF FRC)
private let starVMetalShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VertexIn {
    float2 uv [[attribute(0)]]; // u in [0..1], v in [0..1]
};

struct VertexOut {
    float4 position [[position]];
    float2 texCoord;
};

struct Uniforms {
    float4x4 vpModel;      // proj * viewRot * panelModelMatrix
    float quadHalfW;
    float quadHalfH;
    float distance;
    float curvature;       // 0.0 = flat, 1.0 = cylindrical cinema curve at radius=distance
    float scale;
    float cornerRadius;    // 0.0 = sharp corners, >0 = RayNeo SDF rounded cinema corners
    uint hdrEnabled;
    uint frameIndex;
    float contrastStrength;
    float blackFloor;
    float pivot;
    uint inputIsLinear;
};

struct FrameStats {
    float minLum;
    float maxLum;
    float meanLum;
    float stdLum;
};

vertex VertexOut vertex_main(VertexIn in [[stage_in]],
                             constant Uniforms &u [[buffer(1)]]) {
    VertexOut out;
    float nx = (in.uv.x - 0.5) * 2.0; // -1 .. +1
    float ny = (0.5 - in.uv.y) * 2.0; // +1 (top) .. -1 (bottom)

    float halfW = u.quadHalfW * u.scale;
    float halfH = u.quadHalfH * u.scale;
    float dist = max(0.8, u.distance);

    float3 pos;
    if (u.curvature > 0.001) {
        // Cylindrical arc curving smoothly toward the viewer around radius R = dist / curvature
        float radius = dist / clamp(u.curvature, 0.01, 1.0);
        float arcX = nx * halfW;
        float theta = arcX / radius;
        pos.x = radius * sin(theta);
        pos.y = ny * halfH;
        pos.z = -dist + radius * (1.0 - cos(theta));
    } else {
        pos.x = nx * halfW;
        pos.y = ny * halfH;
        pos.z = -dist;
    }

    out.position = u.vpModel * float4(pos, 1.0);
    out.texCoord = in.uv;
    return out;
}

kernel void analyze_luminance(texture2d<float, access::sample> tex [[texture(0)]],
                              device FrameStats &outStats [[buffer(0)]],
                              constant Uniforms &u [[buffer(1)]],
                              uint2 tid [[thread_position_in_threadgroup]],
                              uint tindex [[thread_index_in_threadgroup]]) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 uv = (float2(tid) + 0.5) / 16.0;
    float3 c = tex.sample(s, uv).rgb;
    float3 lin = (u.inputIsLinear != 0u) ? max(c, 0.0) : pow(max(c, 0.0), 2.2);
    float lum = clamp(dot(lin, float3(0.2126, 0.7152, 0.0722)), 0.0, 4.0);

    // Filter out pure-black letterbox pixels (from RayNeo ArSpaceRenderer.kt) so bars never skew contrast
    float valid = (lum > 0.005) ? 1.0 : 0.0;

    threadgroup float sMin[256];
    threadgroup float sMax[256];
    threadgroup float sSum[256];
    threadgroup float sSumSq[256];
    threadgroup float sCnt[256];

    sMin[tindex] = (valid > 0.5) ? lum : 4.0;
    sMax[tindex] = lum;
    sSum[tindex] = lum * valid;
    sSumSq[tindex] = lum * lum * valid;
    sCnt[tindex] = valid;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint stride = 128; stride > 0; stride >>= 1) {
        if (tindex < stride) {
            sMin[tindex] = min(sMin[tindex], sMin[tindex + stride]);
            sMax[tindex] = max(sMax[tindex], sMax[tindex + stride]);
            sSum[tindex] += sSum[tindex + stride];
            sSumSq[tindex] += sSumSq[tindex + stride];
            sCnt[tindex] += sCnt[tindex + stride];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    if (tindex == 0) {
        float cnt = max(1.0, sCnt[0]);
        float mean = sSum[0] / cnt;
        float var = max(0.0, sSumSq[0] / cnt - mean * mean);
        outStats.minLum = (sCnt[0] >= 8.0) ? sMin[0] : 0.0;
        outStats.maxLum = sMax[0];
        outStats.meanLum = mean;
        outStats.stdLum = (sCnt[0] >= 8.0) ? sqrt(var) : 0.22;
    }
}

static inline float roundedBoxSdf(float2 p, float2 halfSize, float radius) {
    float2 q = abs(p) - halfSize + float2(radius);
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
}

fragment float4 fragment_main(VertexOut in [[stage_in]],
                              texture2d<float> screenTex [[texture(0)]],
                              constant Uniforms &u [[buffer(1)]]) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float4 color = screenTex.sample(s, in.texCoord);
    float3 outRgb = color.rgb;

    float alphaMask = 1.0;
    if (u.cornerRadius > 0.001) {
        float aspect = u.quadHalfW / max(0.001, u.quadHalfH);
        float2 quadDim = float2(aspect * 9.0, 9.0);
        float2 p = (in.texCoord - 0.5) * quadDim;
        float2 halfDim = quadDim * 0.5 - float2(0.02);
        float d = roundedBoxSdf(p, halfDim, u.cornerRadius);
        alphaMask = 1.0 - smoothstep(-0.02, 0.03, d);
        if (alphaMask < 0.01) {
            discard_fragment();
        }
    }

    if (u.hdrEnabled != 0u) {
        // System HDR600 (700 nits Max) -> StarV View OLED micro-display:
        // Auto-contrast + soft-knee highlight shoulder + spatiotemporal TPDF FRC (no auto-brightness)
        float3 lin = (u.inputIsLinear != 0u) ? max(outRgb, 0.0) : pow(max(outRgb, 0.0), 2.2);
        float lum = dot(lin, float3(0.2126, 0.7152, 0.0722));

        float bf = u.blackFloor;
        float lumAdj = max(0.0, (lum - bf) / max(1e-4, 1.0 - bf));

        float lumKnee = (lumAdj <= 0.85)
            ? lumAdj
            : (0.85 + 0.15 * ((lumAdj - 0.85) / ((lumAdj - 0.85) + 0.15)));
        lumKnee = clamp(lumKnee, 0.0, 1.0);

        float p = u.pivot;
        float x = pow(lumKnee, 1.0 / 2.2);
        float y = (x < p)
            ? p * pow(max(x / p, 0.0), u.contrastStrength)
            : 1.0 - (1.0 - p) * pow(max((1.0 - x) / (1.0 - p), 0.0), u.contrastStrength);
        float targetLum = pow(clamp(y, 0.0, 1.0), 2.2);

        float scale = (lum > 1e-5) ? (targetLum / lum) : 0.0;
        float3 outLin = clamp(lin * scale, 0.0, 1.0);
        float3 outSrgb = pow(outLin, 1.0 / 2.2);

        // Spatiotemporal TPDF FRC dithering (eliminates 8-bit OLED gradient banding)
        float framePhase = float(u.frameIndex & 63u);
        float2 dPos = floor(in.position.xy) + float2(framePhase * 5.588238, framePhase * 2.813261);
        float n1 = fract(52.9829189 * fract(dot(dPos, float2(0.06711056, 0.00583715))));
        float n2 = fract(52.9829189 * fract(dot(dPos + float2(17.0, 31.0), float2(0.06711056, 0.00583715))));
        float tpdf = (n1 + n2 - 1.0);
        float3 edgeMask = smoothstep(0.0, 0.004, outSrgb) * (1.0 - smoothstep(0.996, 1.0, outSrgb));
        outRgb = clamp(outSrgb + (tpdf * (0.85 / 255.0)) * edgeMask, 0.0, 1.0);
    }

    return float4(outRgb, alphaMask);
}
"""

// MARK: - Math & Tessellated Screen Mesh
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

private func buildTessellatedUVGrid(segmentsX: Int = 48) -> ([SIMD2<Float>], [UInt16]) {
    var verts: [SIMD2<Float>] = []
    verts.reserveCapacity((segmentsX + 1) * 2)
    for i in 0...segmentsX {
        let u = Float(i) / Float(segmentsX)
        verts.append(SIMD2<Float>(u, 0.0)) // top
        verts.append(SIMD2<Float>(u, 1.0)) // bottom
    }
    var indices: [UInt16] = []
    indices.reserveCapacity(segmentsX * 6)
    for i in 0..<segmentsX {
        let tl = UInt16(i * 2)
        let bl = UInt16(i * 2 + 1)
        let tr = UInt16((i + 1) * 2)
        let br = UInt16((i + 1) * 2 + 1)
        indices.append(contentsOf: [tl, bl, tr, tr, bl, br])
    }
    return (verts, indices)
}

private struct RendererUniforms {
    var vpModel: simd_float4x4
    var quadHalfW: Float
    var quadHalfH: Float
    var distance: Float
    var curvature: Float
    var scale: Float
    var cornerRadius: Float
    var hdrEnabled: UInt32
    var frameIndex: UInt32
    var contrastStrength: Float
    var blackFloor: Float
    var pivot: Float
    var inputIsLinear: UInt32
}

private final class PanelAdaptiveState {
    var smoothedMinLum: Float = 0.0
    var smoothedStdLum: Float = 0.22
    var lastContrast: Float = 1.15
    var lastBlackFloor: Float = 0.0
    var hasValidStats: Bool = false
}

private struct RenderPanel {
    let aspect: Float
    let modelMatrix: simd_float4x4
    let slot: CaptureSlot
    let statsBuffers: [MTLBuffer] // Double-buffered to eliminate CPU/GPU race
    let adaptiveState: PanelAdaptiveState
}

// MARK: - 120Hz StarV Metal Renderer
final class MetalSpaceRenderer: NSObject, MTKViewDelegate, @unchecked Sendable {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let analyzePipelineState: MTLComputePipelineState?
    private let sharedVertexBuffer: MTLBuffer
    private let sharedIndexBuffer: MTLBuffer
    private let sharedIndexCount: Int
    private let placeholderTexture: MTLTexture
    private var textureCache: CVMetalTextureCache?

    private let headTracker: HeadTracker3DoF
    private var stateLock = os_unfair_lock_s()
    private var panels: [RenderPanel] = []
    private var captureTask: Task<Void, Never>?

    // Customizable StarV View optical parameters (thread-safe via stateLock)
    private var _targetScale: Float = 1.0
    private var _targetDistance: Float = ViewConfig.defaultQuadDistance
    private var _targetCurvature: Float = 0.25
    private var _roundedCorners: Bool = true
    private var _hfovDegrees: Float = ViewConfig.nativeHFOVDegrees
    private var _hdrEnabled: Bool = false
    private var _targetRefreshHz: Double = 120.0

    // Smoothed draw-thread animation state
    private var currentScale: Float = 1.0
    private var currentDistance: Float = ViewConfig.defaultQuadDistance
    private var currentCurvature: Float = 0.25
    private var lastDrawTime: CFTimeInterval = 0
    private var frameIndex: UInt32 = 0
    private var statsBufferToggle: Int = 0

    // FPS & Telemetry
    private var fpsWindowStart: CFTimeInterval = CACurrentMediaTime()
    private var fpsWindowFrames: Int = 0
    private var _telemetry = RenderTelemetrySnapshot()

    var targetScale: Float {
        get { os_unfair_lock_lock(&stateLock); defer { os_unfair_lock_unlock(&stateLock) }; return _targetScale }
        set { os_unfair_lock_lock(&stateLock); _targetScale = max(0.6, min(1.8, newValue)); os_unfair_lock_unlock(&stateLock) }
    }

    var targetDistance: Float {
        get { os_unfair_lock_lock(&stateLock); defer { os_unfair_lock_unlock(&stateLock) }; return _targetDistance }
        set { os_unfair_lock_lock(&stateLock); _targetDistance = max(1.5, min(5.0, newValue)); os_unfair_lock_unlock(&stateLock) }
    }

    var targetCurvature: Float {
        get { os_unfair_lock_lock(&stateLock); defer { os_unfair_lock_unlock(&stateLock) }; return _targetCurvature }
        set { os_unfair_lock_lock(&stateLock); _targetCurvature = max(0.0, min(1.0, newValue)); os_unfair_lock_unlock(&stateLock) }
    }

    var roundedCorners: Bool {
        get { os_unfair_lock_lock(&stateLock); defer { os_unfair_lock_unlock(&stateLock) }; return _roundedCorners }
        set { os_unfair_lock_lock(&stateLock); _roundedCorners = newValue; os_unfair_lock_unlock(&stateLock) }
    }

    var hfovDegrees: Float {
        get { os_unfair_lock_lock(&stateLock); defer { os_unfair_lock_unlock(&stateLock) }; return _hfovDegrees }
        set { os_unfair_lock_lock(&stateLock); _hfovDegrees = max(36.0, min(52.0, newValue)); os_unfair_lock_unlock(&stateLock) }
    }

    var hdrEnabled: Bool {
        get { os_unfair_lock_lock(&stateLock); defer { os_unfair_lock_unlock(&stateLock) }; return _hdrEnabled }
        set { os_unfair_lock_lock(&stateLock); _hdrEnabled = newValue; os_unfair_lock_unlock(&stateLock) }
    }

    var targetRefreshHz: Double {
        get { os_unfair_lock_lock(&stateLock); defer { os_unfair_lock_unlock(&stateLock) }; return _targetRefreshHz }
        set { os_unfair_lock_lock(&stateLock); _targetRefreshHz = max(30.0, min(120.0, newValue)); os_unfair_lock_unlock(&stateLock) }
    }

    func telemetrySnapshot() -> RenderTelemetrySnapshot {
        os_unfair_lock_lock(&stateLock)
        let snap = _telemetry
        os_unfair_lock_unlock(&stateLock)
        return snap
    }

    init?(mtkView: MTKView, headTracker: HeadTracker3DoF) {
        guard let dev = mtkView.device, let queue = dev.makeCommandQueue() else { return nil }
        self.device = dev
        self.commandQueue = queue
        self.headTracker = headTracker

        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &textureCache)

        // Low-latency Metal layer configuration
        if let metalLayer = mtkView.layer as? CAMetalLayer {
            metalLayer.displaySyncEnabled = true
            metalLayer.maximumDrawableCount = 2
            metalLayer.framebufferOnly = true
        }

        do {
            let lib = try dev.makeLibrary(source: starVMetalShaderSource, options: nil)
            let vDesc = MTLVertexDescriptor()
            vDesc.attributes[0].format = .float2
            vDesc.attributes[0].offset = 0
            vDesc.attributes[0].bufferIndex = 0
            vDesc.layouts[0].stride = MemoryLayout<SIMD2<Float>>.stride

            let pDesc = MTLRenderPipelineDescriptor()
            pDesc.vertexFunction = lib.makeFunction(name: "vertex_main")
            pDesc.fragmentFunction = lib.makeFunction(name: "fragment_main")
            pDesc.vertexDescriptor = vDesc
            let att = pDesc.colorAttachments[0]!
            att.pixelFormat = mtkView.colorPixelFormat
            att.isBlendingEnabled = true
            att.rgbBlendOperation = .add
            att.alphaBlendOperation = .add
            att.sourceRGBBlendFactor = .sourceAlpha
            att.destinationRGBBlendFactor = .oneMinusSourceAlpha
            att.sourceAlphaBlendFactor = .one
            att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            self.pipelineState = try dev.makeRenderPipelineState(descriptor: pDesc)

            if let analyzeFn = lib.makeFunction(name: "analyze_luminance") {
                self.analyzePipelineState = try? dev.makeComputePipelineState(function: analyzeFn)
            } else {
                self.analyzePipelineState = nil
            }
        } catch {
            DiagnosticsLog.shared.log("Metal", "Pipeline compile error: \(error)", level: .error)
            return nil
        }

        let (verts, inds) = buildTessellatedUVGrid(segmentsX: 48)
        self.sharedVertexBuffer = dev.makeBuffer(bytes: verts, length: verts.count * MemoryLayout<SIMD2<Float>>.stride, options: .storageModeShared)!
        self.sharedIndexBuffer = dev.makeBuffer(bytes: inds, length: inds.count * MemoryLayout<UInt16>.stride, options: .storageModeShared)!
        self.sharedIndexCount = inds.count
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
                    pixels[idx + 0] = 240; pixels[idx + 1] = 190; pixels[idx + 2] = 60; pixels[idx + 3] = 255
                } else {
                    let grid = (x % 32 == 0) || (y % 32 == 0)
                    let v: UInt8 = grid ? 38 : 18
                    pixels[idx + 0] = v; pixels[idx + 1] = v; pixels[idx + 2] = v; pixels[idx + 3] = 255
                }
            }
        }
        tex.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: pixels, bytesPerRow: width * 4)
        return tex
    }

    func configurePanels(
        displays: [(displayID: CGDirectDisplayID, width: UInt32, height: UInt32, yawDeg: Float)],
        refreshHz: Double
    ) {
        captureTask?.cancel()
        os_unfair_lock_lock(&stateLock)
        let oldPanels = panels
        panels = []
        let isHDR = _hdrEnabled
        _targetRefreshHz = refreshHz
        os_unfair_lock_unlock(&stateLock)

        for p in oldPanels { p.slot.stop() }

        var newPanels: [RenderPanel] = []
        for (idx, item) in displays.enumerated() {
            let aspect = Float(item.width) / max(1.0, Float(item.height))
            let model = rotationYMatrix(item.yawDeg * .pi / 180.0)
            let slot = CaptureSlot(
                displayID: item.displayID,
                index: idx,
                hdrEnabled: isHDR,
                targetRefreshHz: refreshHz,
                textureCache: textureCache
            )
            let sb0 = device.makeBuffer(length: MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared)!
            let sb1 = device.makeBuffer(length: MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared)!
            memset(sb0.contents(), 0, MemoryLayout<SIMD4<Float>>.stride)
            memset(sb1.contents(), 0, MemoryLayout<SIMD4<Float>>.stride)

            newPanels.append(RenderPanel(
                aspect: aspect,
                modelMatrix: model,
                slot: slot,
                statsBuffers: [sb0, sb1],
                adaptiveState: PanelAdaptiveState()
            ))
        }

        os_unfair_lock_lock(&stateLock)
        panels = newPanels
        os_unfair_lock_unlock(&stateLock)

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
                    DiagnosticsLog.shared.log("Capture", "Waiting for \(targetIDs.count) virtual display(s) (found \(matched.count), attempt \(attempt))")
                    try await Task.sleep(nanoseconds: 250_000_000)
                } catch {
                    DiagnosticsLog.shared.log("Capture", "SCShareableContent failed (grant Screen Recording permission): \(error.localizedDescription)", level: .warn)
                    return
                }
            }

            if Task.isCancelled { return }
            for slot in slots {
                guard let scDisp = matched[slot.displayID] else {
                    DiagnosticsLog.shared.log("Capture", "Virtual display \(slot.displayID) missing from SCShareableContent", level: .warn)
                    continue
                }
                do {
                    try await slot.start(with: scDisp)
                } catch {
                    DiagnosticsLog.shared.log("Capture", "Failed starting SCStream id=\(slot.displayID): \(error.localizedDescription)", level: .error)
                }
            }
        }
    }

    func stopAll() {
        captureTask?.cancel()
        os_unfair_lock_lock(&stateLock)
        let oldPanels = panels
        panels = []
        os_unfair_lock_unlock(&stateLock)
        for p in oldPanels { p.slot.stop() }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let cmdBuf = commandQueue.makeCommandBuffer() else { return }

        let now = CACurrentMediaTime()
        let dt = lastDrawTime > 0 ? Float(min(0.05, max(0.001, now - lastDrawTime))) : Float(1.0 / 120.0)
        lastDrawTime = now

        os_unfair_lock_lock(&stateLock)
        let activePanels = panels
        let tScale = _targetScale
        let tDist = _targetDistance
        let tCurve = _targetCurvature
        let useRounded = _roundedCorners
        let hfov = _hfovDegrees
        let isHDR = _hdrEnabled
        let targetHz = _targetRefreshHz
        os_unfair_lock_unlock(&stateLock)

        frameIndex &+= 1

        // Frame-rate independent smooth animation (works identically at 60Hz, 90Hz, 120Hz)
        let animAlpha = 1.0 - pow(1.0 - 0.18, dt * 60.0)
        currentScale += (tScale - currentScale) * animAlpha
        currentDistance += (tDist - currentDistance) * animAlpha
        currentCurvature += (tCurve - currentCurvature) * animAlpha

        // Throttle HDR luminance compute pass to every 6 frames (~20Hz at 120fps) and double-buffer to avoid CPU/GPU race
        let shouldAnalyze = isHDR && ((frameIndex % 6) == 0)
        let writeStatsIdx = statsBufferToggle
        let readStatsIdx = 1 - statsBufferToggle

        if shouldAnalyze, let analyzePSO = analyzePipelineState, !activePanels.isEmpty,
           let cEnc = cmdBuf.makeComputeCommandEncoder() {
            cEnc.setComputePipelineState(analyzePSO)
            let tgSize = MTLSize(width: 16, height: 16, depth: 1)
            let tgCount = MTLSize(width: 1, height: 1, depth: 1)
            for panel in activePanels {
                let tex = panel.slot.latestTexture() ?? placeholderTexture
                var analyzeU = RendererUniforms(
                    vpModel: matrix_identity_float4x4,
                    quadHalfW: 0.5 * ViewConfig.quadHeight * panel.aspect,
                    quadHalfH: 0.5 * ViewConfig.quadHeight,
                    distance: currentDistance,
                    curvature: currentCurvature,
                    scale: currentScale,
                    cornerRadius: 0,
                    hdrEnabled: 1,
                    frameIndex: frameIndex,
                    contrastStrength: 1.15,
                    blackFloor: 0.0,
                    pivot: 0.48,
                    inputIsLinear: (tex.pixelFormat == .rgba16Float) ? 1 : 0
                )
                cEnc.setTexture(tex, index: 0)
                cEnc.setBuffer(panel.statsBuffers[writeStatsIdx], offset: 0, index: 0)
                cEnc.setBytes(&analyzeU, length: MemoryLayout<RendererUniforms>.stride, index: 1)
                cEnc.dispatchThreadgroups(tgCount, threadsPerThreadgroup: tgSize)
            }
            cEnc.endEncoding()
            statsBufferToggle = readStatsIdx
        }

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else { return }

        let drawW = Int(view.drawableSize.width)
        let drawH = Int(view.drawableSize.height)
        let viewAspect = Float(view.drawableSize.width / max(1, view.drawableSize.height))
        let vfovDeg = ViewConfig.vfovDegrees(forHFOVDegrees: hfov, aspect: 16.0 / 9.0)
        let proj = perspectiveMatrix(
            fovYRadians: vfovDeg * .pi / 180.0,
            aspect: viewAspect,
            nearZ: 0.1,
            farZ: 50.0
        )
        let viewRot = headTracker.viewMatrix()
        let vp = proj * viewRot

        enc.setRenderPipelineState(pipelineState)
        enc.setVertexBuffer(sharedVertexBuffer, offset: 0, index: 0)

        var reportMinLum: Float = 0
        var reportStdLum: Float = 0.22
        var reportContrast: Float = 1.15
        var reportBlackFloor: Float = 0

        for (idx, panel) in activePanels.enumerated() {
            var contrastStrength: Float = 1.15
            var blackFloor: Float = 0.0
            if isHDR {
                let st = panel.adaptiveState
                if shouldAnalyze {
                    if st.hasValidStats {
                        let stats = panel.statsBuffers[readStatsIdx].contents().bindMemory(to: SIMD4<Float>.self, capacity: 1).pointee
                        if stats.x.isFinite && stats.w.isFinite {
                            let ema: Float = 0.18
                            st.smoothedMinLum += (stats.x - st.smoothedMinLum) * ema
                            st.smoothedStdLum += (stats.w - st.smoothedStdLum) * ema
                        }
                    }
                    st.hasValidStats = true
                    // RayNeo-calibrated gentle black floor (never crushes dark OLED detail)
                    if st.smoothedMinLum > 0.006 {
                        st.lastBlackFloor = min((st.smoothedMinLum - 0.006) * 0.45, 0.015)
                    } else {
                        st.lastBlackFloor = 0.0
                    }
                    let spreadT = max(0.0, min(1.0, (st.smoothedStdLum - 0.10) / 0.22))
                    st.lastContrast = 1.26 - spreadT * 0.18
                }
                contrastStrength = st.lastContrast
                blackFloor = st.lastBlackFloor
                if idx == 0 {
                    reportMinLum = st.smoothedMinLum
                    reportStdLum = st.smoothedStdLum
                    reportContrast = contrastStrength
                    reportBlackFloor = blackFloor
                }
            }

            let tex = panel.slot.latestTexture() ?? placeholderTexture
            let halfH = ViewConfig.quadHeight * 0.5
            let halfW = halfH * panel.aspect

            var uniforms = RendererUniforms(
                vpModel: vp * panel.modelMatrix,
                quadHalfW: halfW,
                quadHalfH: halfH,
                distance: currentDistance,
                curvature: currentCurvature,
                scale: currentScale,
                cornerRadius: useRounded ? 0.34 : 0.0,
                hdrEnabled: isHDR ? 1 : 0,
                frameIndex: frameIndex,
                contrastStrength: contrastStrength,
                blackFloor: blackFloor,
                pivot: 0.48,
                inputIsLinear: (tex.pixelFormat == .rgba16Float) ? 1 : 0
            )
            enc.setVertexBytes(&uniforms, length: MemoryLayout<RendererUniforms>.stride, index: 1)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<RendererUniforms>.stride, index: 1)
            enc.setFragmentTexture(tex, index: 0)
            enc.drawIndexedPrimitives(
                type: .triangle,
                indexCount: sharedIndexCount,
                indexType: .uint16,
                indexBuffer: sharedIndexBuffer,
                indexBufferOffset: 0
            )
        }

        enc.endEncoding()
        cmdBuf.present(drawable)
        cmdBuf.commit()

        // Measure actual render FPS
        fpsWindowFrames += 1
        let fpsElapsed = now - fpsWindowStart
        if fpsElapsed >= 0.5 {
            let fps = Double(fpsWindowFrames) / fpsElapsed
            fpsWindowFrames = 0
            fpsWindowStart = now
            let activeCount = activePanels.reduce(0) { $0 + ($1.slot.isActive ? 1 : 0) }
            os_unfair_lock_lock(&stateLock)
            _telemetry.measuredFPS = fps
            _telemetry.targetRefreshHz = targetHz
            _telemetry.drawableWidth = drawW
            _telemetry.drawableHeight = drawH
            _telemetry.activeStreams = activeCount
            _telemetry.hdrEnabled = isHDR
            _telemetry.minLum = reportMinLum
            _telemetry.stdLum = reportStdLum
            _telemetry.contrastStrength = reportContrast
            _telemetry.blackFloor = reportBlackFloor
            os_unfair_lock_unlock(&stateLock)
        }
    }
}
