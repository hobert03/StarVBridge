import Foundation
import Metal
import CoreVideo
import CoreMedia
import ScreenCaptureKit
import os

/// Per-display ScreenCaptureKit stream slot with automatic error handling & zero-copy CVMetalTextureCache.
final class CaptureSlot: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let displayID: CGDirectDisplayID
    private let hdrEnabled: Bool
    private let targetRefreshHz: Double
    private let textureCache: CVMetalTextureCache?
    private let captureQueue: DispatchQueue
    private let onStreamError: ((CGDirectDisplayID, Error) -> Void)?

    private struct SlotState: @unchecked Sendable {
        var currentTexture: MTLTexture?
        var currentCVTex: CVMetalTexture?
        var stream: SCStream?
        var isStopped: Bool = false
    }
    private let stateLock = OSAllocatedUnfairLock(initialState: SlotState())
    private var frameCounter: UInt64 = 0

    var isActive: Bool {
        stateLock.withLock { !$0.isStopped && ($0.stream != nil) }
    }

    init(
        displayID: CGDirectDisplayID,
        index: Int,
        hdrEnabled: Bool,
        targetRefreshHz: Double,
        textureCache: CVMetalTextureCache?,
        onStreamError: ((CGDirectDisplayID, Error) -> Void)? = nil
    ) {
        self.displayID = displayID
        self.hdrEnabled = hdrEnabled
        self.targetRefreshHz = max(30.0, min(120.0, targetRefreshHz))
        self.textureCache = textureCache
        self.onStreamError = onStreamError
        self.captureQueue = DispatchQueue(label: "com.starv.starvbridge.scstream.\(index)", qos: .userInteractive)
        super.init()
    }

    func start(with scDisplay: SCDisplay) async throws {
        guard stateLock.withLock({ !$0.isStopped }) else { return }
        let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = scDisplay.width
        cfg.height = scDisplay.height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(30, Int32(round(targetRefreshHz)))))
        if hdrEnabled {
            cfg.pixelFormat = kCVPixelFormatType_64RGBAHalf
            cfg.colorSpaceName = CGColorSpace.extendedLinearSRGB
            if #available(macOS 15.0, *) {
                cfg.captureDynamicRange = .hdrLocalDisplay
            }
        } else {
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
        }
        cfg.showsCursor = true
        cfg.queueDepth = 3

        let scStream = SCStream(filter: filter, configuration: cfg, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await scStream.startCapture()
        let stoppedNow = stateLock.withLock { state -> Bool in
            if state.isStopped { return true }
            state.stream = scStream
            return false
        }
        if stoppedNow {
            try? await scStream.stopCapture()
            return
        }
        DiagnosticsLog.shared.log(
            "Capture",
            "SCStream active id=\(scDisplay.displayID) (\(scDisplay.width)×\(scDisplay.height) @ \(Int(round(targetRefreshHz)))Hz, hdr=\(hdrEnabled))"
        )
    }

    func stop() {
        let active = stateLock.withLock { state -> SCStream? in
            state.isStopped = true
            let s = state.stream
            state.stream = nil
            state.currentTexture = nil
            state.currentCVTex = nil
            return s
        }
        if let active = active {
            Task {
                try? await active.stopCapture()
            }
        }
    }

    func latestTexture() -> MTLTexture? {
        stateLock.withLock { $0.currentTexture }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let cache = textureCache else { return }

        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let pfmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let mtlFormat: MTLPixelFormat = (pfmt == kCVPixelFormatType_64RGBAHalf) ? .rgba16Float : .bgra8Unorm

        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil, mtlFormat, w, h, 0, &cvTex
        )
        if status == kCVReturnSuccess, let cvTex = cvTex, let mtlTex = CVMetalTextureGetTexture(cvTex) {
            stateLock.withLockUnchecked { state in
                if !state.isStopped {
                    state.currentCVTex = cvTex
                    state.currentTexture = mtlTex
                }
            }
            frameCounter &+= 1
            if (frameCounter & 31) == 0 {
                CVMetalTextureCacheFlush(cache, 0)
            }
        }
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let wasStopped = stateLock.withLock { state -> Bool in
            let s = state.isStopped
            state.stream = nil
            return s
        }
        if !wasStopped {
            DiagnosticsLog.shared.log("Capture", "SCStream id=\(displayID) stopped unexpectedly: \(error.localizedDescription)", level: .warn)
            onStreamError?(displayID, error)
        }
    }
}
