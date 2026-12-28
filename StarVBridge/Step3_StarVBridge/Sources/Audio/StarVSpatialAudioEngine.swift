import Foundation
import CoreAudio
import AudioToolbox
import QuartzCore
import os

/// Refactored, RT-safe Open-Ear Spatial Audio Engine tailored for MEIZU / MYVU StarV View (XGG010C):
/// - Hardware: Dual symmetric AAC 2408 (20×8×3mm) open-ear speakers + Dual Awinic AW88166 Smart-K amps
/// - Incorporates RayNeo `OpenEarAudioProcessor.kt` acoustic voicing:
///   * 60 Hz 2nd-order Butterworth HPF (AAC2408 excursion protection)
///   * 160 Hz +2.2 dB Low-Shelf (warm body compensating open-ear leakage)
///   * 3.2 kHz -1.5 dB Peaking EQ, Q=1.2 (tames open-ear cavity harshness)
///   * 10 kHz +1.5 dB High-Shelf (openness & vocal clarity)
///   * 1.22× Mid/Side stereo stage + gentle 650 Hz bs2b crossfeed
///   * AW88166 0.88 soft-knee tanh peak limiter + 40 ms click-free fade-in
/// - Supports both 0 DoF (fixed open-ear cinema stage) and 3 DoF (head-tracked Woodworth ITD + ILD + shadow)
/// - Dedicated async lifecycle queue (never blocks UI thread with usleep) & zero RT-thread file I/O.
final class StarVSpatialAudioEngine: @unchecked Sendable {
    private struct Biquad {
        var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
        var z1: Float = 0, z2: Float = 0

        mutating func reset() { z1 = 0; z2 = 0 }

        @inline(__always)
        mutating func process(_ x: Float) -> Float {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            if !y.isFinite || abs(y) < 1e-24 {
                if !y.isFinite { z1 = 0; z2 = 0; return 0 }
            }
            return y
        }

        mutating func setHighPass(freq: Float, q: Float = 0.70710678, sampleRate: Float) {
            let w0 = 2.0 * Float.pi * min(freq, sampleRate * 0.45) / sampleRate
            let cosW0 = cos(w0)
            let alpha = sin(w0) / (2.0 * max(0.1, q))
            let a0 = 1.0 + alpha
            b0 = ((1.0 + cosW0) * 0.5) / a0
            b1 = -(1.0 + cosW0) / a0
            b2 = b0
            a1 = (-2.0 * cosW0) / a0
            a2 = (1.0 - alpha) / a0
        }

        mutating func setLowPass(freq: Float, q: Float = 0.70710678, sampleRate: Float) {
            let w0 = 2.0 * Float.pi * min(freq, sampleRate * 0.45) / sampleRate
            let cosW0 = cos(w0)
            let alpha = sin(w0) / (2.0 * max(0.1, q))
            let a0 = 1.0 + alpha
            b0 = ((1.0 - cosW0) * 0.5) / a0
            b1 = (1.0 - cosW0) / a0
            b2 = b0
            a1 = (-2.0 * cosW0) / a0
            a2 = (1.0 - alpha) / a0
        }

        mutating func setPeakingEQ(freq: Float, q: Float, gainDB: Float, sampleRate: Float) {
            let A = pow(10.0, gainDB / 40.0)
            let w0 = 2.0 * Float.pi * min(freq, sampleRate * 0.45) / sampleRate
            let cosW0 = cos(w0)
            let alpha = sin(w0) / (2.0 * max(0.1, q))
            let a0 = 1.0 + alpha / A
            b0 = (1.0 + alpha * A) / a0
            b1 = (-2.0 * cosW0) / a0
            b2 = (1.0 - alpha * A) / a0
            a1 = (-2.0 * cosW0) / a0
            a2 = (1.0 - alpha / A) / a0
        }

        mutating func setLowShelf(freq: Float, slope: Float = 0.85, gainDB: Float, sampleRate: Float) {
            let A = pow(10.0, gainDB / 40.0)
            let w0 = 2.0 * Float.pi * min(freq, sampleRate * 0.45) / sampleRate
            let cosW0 = cos(w0)
            let sinW0 = sin(w0)
            let alpha = sinW0 * 0.5 * sqrt((A + 1.0 / A) * (1.0 / max(0.2, slope) - 1.0) + 2.0)
            let twoSqrtAAlpha = 2.0 * sqrt(A) * alpha
            let a0 = (A + 1.0) + (A - 1.0) * cosW0 + twoSqrtAAlpha
            b0 = (A * ((A + 1.0) - (A - 1.0) * cosW0 + twoSqrtAAlpha)) / a0
            b1 = (2.0 * A * ((A - 1.0) - (A + 1.0) * cosW0)) / a0
            b2 = (A * ((A + 1.0) - (A - 1.0) * cosW0 - twoSqrtAAlpha)) / a0
            a1 = (-2.0 * ((A - 1.0) + (A + 1.0) * cosW0)) / a0
            a2 = ((A + 1.0) + (A - 1.0) * cosW0 - twoSqrtAAlpha) / a0
        }

        mutating func setHighShelf(freq: Float, slope: Float = 0.85, gainDB: Float, sampleRate: Float) {
            let A = pow(10.0, gainDB / 40.0)
            let w0 = 2.0 * Float.pi * min(freq, sampleRate * 0.45) / sampleRate
            let cosW0 = cos(w0)
            let sinW0 = sin(w0)
            let alpha = sinW0 * 0.5 * sqrt((A + 1.0 / A) * (1.0 / max(0.2, slope) - 1.0) + 2.0)
            let twoSqrtAAlpha = 2.0 * sqrt(A) * alpha
            let a0 = (A + 1.0) - (A - 1.0) * cosW0 + twoSqrtAAlpha
            b0 = (A * ((A + 1.0) + (A - 1.0) * cosW0 + twoSqrtAAlpha)) / a0
            b1 = (-2.0 * A * ((A - 1.0) + (A + 1.0) * cosW0)) / a0
            b2 = (A * ((A + 1.0) + (A - 1.0) * cosW0 - twoSqrtAAlpha)) / a0
            a1 = (2.0 * ((A - 1.0) - (A + 1.0) * cosW0)) / a0
            a2 = ((A + 1.0) - (A - 1.0) * cosW0 - twoSqrtAAlpha) / a0
        }
    }

    private struct DelayLine {
        private var buffer: [Float]
        private var writeIdx: Int = 0
        private let mask: Int

        init(capacityPowerOfTwo: Int = 256) {
            self.buffer = [Float](repeating: 0, count: capacityPowerOfTwo)
            self.mask = capacityPowerOfTwo - 1
        }

        mutating func reset() {
            for i in 0..<buffer.count { buffer[i] = 0 }
            writeIdx = 0
        }

        @inline(__always)
        mutating func write(_ x: Float) {
            buffer[writeIdx] = x
            writeIdx = (writeIdx + 1) & mask
        }

        @inline(__always)
        func read(delaySamples: Float) -> Float {
            let d = max(0.0, min(Float(mask - 2), delaySamples))
            let i0 = Int(d)
            let frac = d - Float(i0)
            let idx0 = (writeIdx - 1 - i0) & mask
            let idx1 = (idx0 - 1) & mask
            return buffer[idx0] * (1.0 - frac) + buffer[idx1] * frac
        }
    }

    private let lifecycleQueue = DispatchQueue(label: "com.starv.starvbridge.audio.lifecycle", qos: .userInitiated)
    private var lock = os_unfair_lock_s()

    private var _isEnabled: Bool = false
    private var _audioMode: SpatialAudioMode = .zeroDoF
    private var _statusDescription: String = "未啟用 · Ctrl+Opt+A 開關"
    private var selfExcluded: Bool = false
    private var didLogCallbackFormat: Bool = false
    private var targetInputBufferCount: Int = 0
    private var diagSummary: String = ""

    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var audioActivity: NSObjectProtocol?
    private var defaultOutListenerBlock: AudioObjectPropertyListenerBlock?
    private var sampleRateListenerBlock: AudioObjectPropertyListenerBlock?
    private var observedTargetID: AudioObjectID = kAudioObjectUnknown
    private var savedDefaultOutputID: AudioObjectID = kAudioObjectUnknown
    private var suppressRouteChangeUntil: CFTimeInterval = 0
    private var restartWorkItem: DispatchWorkItem?
    private var targetDeviceName: String = ""

    private weak var headTracker: HeadTracker3DoF?
    var onStateChanged: (() -> Void)?

    // Real-time DSP state (accessed exclusively by CoreAudio IOProc after configureDSP)
    private var sampleRate: Float = 48000.0
    private var wetFade: Float = 0.0
    private var wetFadeStep: Float = 1.0 / (48000.0 * 0.04)
    private var smoothedYaw: Float = 0.0

    // 3DoF single-path Woodworth ITD + head-shadow (no multi-tap comb filtering)
    private var delayL = DelayLine(capacityPowerOfTwo: 256)
    private var delayR = DelayLine(capacityPowerOfTwo: 256)
    private var shadowLPFL = Biquad()
    private var shadowLPFR = Biquad()

    // 650 Hz 1-pole bs2b-style open-ear crossfeed
    private var cfAlpha: Float = 0.08
    private var cfStateL: Float = 0.0
    private var cfStateR: Float = 0.0

    // AAC2408 voicing + excursion protection (4-stage biquad chain per channel)
    private var hpfL = Biquad()
    private var hpfR = Biquad()
    private var lowShelfL = Biquad()
    private var lowShelfR = Biquad()
    private var presenceL = Biquad()
    private var presenceR = Biquad()
    private var airL = Biquad()
    private var airR = Biquad()

    init(headTracker: HeadTracker3DoF) {
        self.headTracker = headTracker
        configureDSP(sampleRate: 48000.0)
    }

    deinit {
        stopSync(restoreDefaultOutput: true)
    }

    var isEnabled: Bool {
        os_unfair_lock_lock(&lock)
        let val = _isEnabled
        os_unfair_lock_unlock(&lock)
        return val
    }

    var audioMode: SpatialAudioMode {
        get {
            os_unfair_lock_lock(&lock)
            let m = _audioMode
            os_unfair_lock_unlock(&lock)
            return m
        }
        set {
            os_unfair_lock_lock(&lock)
            _audioMode = newValue
            if _isEnabled {
                _statusDescription = "\(newValue.title) · \(targetDeviceName) (\(Int(sampleRate))Hz)"
            }
            os_unfair_lock_unlock(&lock)
            notifyStateChanged()
        }
    }

    var statusDescription: String {
        os_unfair_lock_lock(&lock)
        let s = _statusDescription
        os_unfair_lock_unlock(&lock)
        return s
    }

    func setEnabled(_ enabled: Bool) {
        lifecycleQueue.async { [weak self] in
            guard let self = self else { return }
            if enabled {
                if !self.isEnabled {
                    self.startEngineSync(isRestart: false)
                }
            } else {
                if self.isEnabled {
                    self.stopSync(restoreDefaultOutput: true)
                }
            }
        }
    }

    func stopBlockingForExit() {
        lifecycleQueue.sync {
            self.stopSync(restoreDefaultOutput: true)
        }
    }

    private func notifyStateChanged() {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChanged?()
        }
    }

    private func configureDSP(sampleRate sr: Float) {
        self.sampleRate = max(8000.0, sr)
        self.wetFade = 0.0
        self.wetFadeStep = 1.0 / (self.sampleRate * 0.04) // 40ms smooth fade-in
        self.smoothedYaw = 0.0

        delayL.reset()
        delayR.reset()
        shadowLPFL.reset()
        shadowLPFR.reset()
        shadowLPFL.setLowPass(freq: 3400.0, q: 0.707, sampleRate: self.sampleRate)
        shadowLPFR.setLowPass(freq: 3400.0, q: 0.707, sampleRate: self.sampleRate)

        let rc = 1.0 / (2.0 * Float.pi * 650.0)
        let dt = 1.0 / self.sampleRate
        cfAlpha = dt / (rc + dt)
        cfStateL = 0
        cfStateR = 0

        // RayNeo / StarV View AAC2408 (20×8×3mm) acoustic tuning
        hpfL.reset(); hpfR.reset()
        hpfL.setHighPass(freq: 60.0, q: 0.7071, sampleRate: self.sampleRate)
        hpfR.setHighPass(freq: 60.0, q: 0.7071, sampleRate: self.sampleRate)

        lowShelfL.reset(); lowShelfR.reset()
        lowShelfL.setLowShelf(freq: 160.0, slope: 0.85, gainDB: 2.2, sampleRate: self.sampleRate)
        lowShelfR.setLowShelf(freq: 160.0, slope: 0.85, gainDB: 2.2, sampleRate: self.sampleRate)

        presenceL.reset(); presenceR.reset()
        presenceL.setPeakingEQ(freq: 3200.0, q: 1.2, gainDB: -1.5, sampleRate: self.sampleRate)
        presenceR.setPeakingEQ(freq: 3200.0, q: 1.2, gainDB: -1.5, sampleRate: self.sampleRate)

        airL.reset(); airR.reset()
        airL.setHighShelf(freq: 10000.0, slope: 0.85, gainDB: 1.5, sampleRate: self.sampleRate)
        airR.setHighShelf(freq: 10000.0, slope: 0.85, gainDB: 1.5, sampleRate: self.sampleRate)
    }

    // MARK: - CoreAudio Device Discovery & Routing

    private func findTargetOutputDevice() -> (id: AudioObjectID, uid: String, name: String)? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return nil }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var devIDs = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devIDs) == noErr else {
            return nil
        }

        let keywords = ["StarV", "XGG", "MYVU", "LT7911", "View"]
        var candidates: [(id: AudioObjectID, uid: String, name: String)] = []
        for dev in devIDs {
            var outAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            if AudioObjectGetPropertyDataSize(dev, &outAddr, 0, nil, &streamSize) != noErr || streamSize == 0 {
                continue
            }
            let name = Self.getStringProperty(dev, selector: kAudioObjectPropertyName) ?? "Audio Device"
            let uid = Self.getStringProperty(dev, selector: kAudioDevicePropertyDeviceUID) ?? ""
            if uid.isEmpty || name.contains("StarVBridge") { continue }
            candidates.append((dev, uid, name))
        }

        for c in candidates {
            if keywords.contains(where: { c.name.localizedCaseInsensitiveContains($0) }) {
                return c
            }
        }

        let defID = Self.defaultOutputDeviceID()
        if defID != kAudioObjectUnknown,
           let uid = Self.getStringProperty(defID, selector: kAudioDevicePropertyDeviceUID) {
            let name = Self.getStringProperty(defID, selector: kAudioObjectPropertyName) ?? "Default Output"
            return (defID, uid, name)
        }
        return candidates.first
    }

    private static func getStringProperty(_ objID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let err = AudioObjectGetPropertyData(objID, &addr, 0, nil, &size, &cfStr)
        guard err == noErr, let unm = cfStr else { return nil }
        return unm.takeRetainedValue() as String
    }

    private func resolveSelfProcessObjectID() -> AudioObjectID {
        var selfPID = ProcessInfo.processInfo.processIdentifier
        var selfObjID: AudioObjectID = kAudioObjectUnknown
        var pidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var objSize = UInt32(MemoryLayout<AudioObjectID>.size)
        if AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &pidAddr,
            UInt32(MemoryLayout<pid_t>.size),
            &selfPID,
            &objSize,
            &selfObjID
        ) == noErr && selfObjID != kAudioObjectUnknown {
            return selfObjID
        }

        var listAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var listSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &listAddr, 0, nil, &listSize) == noErr,
              listSize > 0 else { return kAudioObjectUnknown }
        let count = Int(listSize) / MemoryLayout<AudioObjectID>.size
        var procIDs = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &listAddr, 0, nil, &listSize, &procIDs) == noErr else {
            return kAudioObjectUnknown
        }
        var procPIDAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        for obj in procIDs where obj != kAudioObjectUnknown {
            var p: pid_t = 0
            var pSize = UInt32(MemoryLayout<pid_t>.size)
            if AudioObjectGetPropertyData(obj, &procPIDAddr, 0, nil, &pSize, &p) == noErr && p == selfPID {
                return obj
            }
        }
        return kAudioObjectUnknown
    }

    private static func inputBufferCount(for deviceID: AudioObjectID) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let listPtr = raw.assumingMemoryBound(to: AudioBufferList.self)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, listPtr) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(listPtr).count
    }

    private static func streamASBDString(_ deviceID: AudioObjectID, scope: AudioObjectPropertyScope) -> String {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let err = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &asbd)
        guard err == noErr else { return "err=\(err)" }
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        return "sr=\(Int(asbd.mSampleRate)) ch=\(asbd.mChannelsPerFrame) bits=\(asbd.mBitsPerChannel) float=\(isFloat) nonInterleaved=\(isNonInterleaved)"
    }

    private static func defaultOutputDeviceID() -> AudioObjectID {
        var defAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var defID: AudioObjectID = kAudioObjectUnknown
        var defSize = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defAddr, 0, nil, &defSize, &defID) == noErr else {
            return kAudioObjectUnknown
        }
        return defID
    }

    @discardableResult
    private static func setDefaultOutputDevice(_ deviceID: AudioObjectID) -> Bool {
        guard deviceID != kAudioObjectUnknown else { return false }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dev = deviceID
        return AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr, 0, nil,
            UInt32(MemoryLayout<AudioObjectID>.size), &dev
        ) == noErr
    }

    private static func findBuiltInOutputDevice(excluding excludedID: AudioObjectID) -> AudioObjectID {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return kAudioObjectUnknown }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var devIDs = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devIDs) == noErr else {
            return kAudioObjectUnknown
        }
        for dev in devIDs where dev != excludedID && dev != kAudioObjectUnknown {
            var outAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            if AudioObjectGetPropertyDataSize(dev, &outAddr, 0, nil, &streamSize) != noErr || streamSize == 0 {
                continue
            }
            var tAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyTransportType,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var transport: UInt32 = 0
            var tSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(dev, &tAddr, 0, nil, &tSize, &transport) == noErr,
               transport == kAudioDeviceTransportTypeBuiltIn {
                return dev
            }
        }
        return kAudioObjectUnknown
    }

    private func installListeners(targetID: AudioObjectID) {
        removeListeners()
        var defAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let defBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleRestart(reason: "DefaultOutputDevice changed")
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defAddr, lifecycleQueue, defBlock) == noErr {
            defaultOutListenerBlock = defBlock
        }

        var srAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let srBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleRestart(reason: "NominalSampleRate changed")
        }
        if AudioObjectAddPropertyListenerBlock(targetID, &srAddr, lifecycleQueue, srBlock) == noErr {
            sampleRateListenerBlock = srBlock
            observedTargetID = targetID
        }
    }

    private func removeListeners() {
        restartWorkItem?.cancel()
        restartWorkItem = nil
        if let defBlock = defaultOutListenerBlock {
            var defAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defAddr, lifecycleQueue, defBlock)
            defaultOutListenerBlock = nil
        }
        if let srBlock = sampleRateListenerBlock, observedTargetID != kAudioObjectUnknown {
            var srAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(observedTargetID, &srAddr, lifecycleQueue, srBlock)
            sampleRateListenerBlock = nil
            observedTargetID = kAudioObjectUnknown
        }
    }

    private func scheduleRestart(reason: String) {
        guard isEnabled else { return }
        if reason.contains("DefaultOutputDevice") && CACurrentMediaTime() < suppressRouteChangeUntil {
            return
        }
        restartWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.isEnabled else { return }
            DiagnosticsLog.shared.log("Audio", "Restarting spatial audio engine: \(reason)")
            self.startEngineSync(isRestart: true)
        }
        restartWorkItem = item
        lifecycleQueue.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    // MARK: - Start / Stop (Runs on lifecycleQueue — never blocks Main Thread)

    private func startEngineSync(isRestart: Bool) {
        stopSync(restoreDefaultOutput: false)

        guard let target = findTargetOutputDevice() else {
            os_unfair_lock_lock(&lock)
            _isEnabled = false
            _statusDescription = "找不到音訊輸出裝置"
            os_unfair_lock_unlock(&lock)
            notifyStateChanged()
            return
        }

        let targetInBufCount = Self.inputBufferCount(for: target.id)

        // Bridge DefaultOutput away from StarV View before creating Process Tap so built-in speaker stays muted
        var defaultOutID = Self.defaultOutputDeviceID()
        var bridgedFromDefault = false
        if target.id == defaultOutID {
            let builtInID = Self.findBuiltInOutputDevice(excluding: target.id)
            if builtInID != kAudioObjectUnknown && Self.setDefaultOutputDevice(builtInID) {
                if !isRestart || savedDefaultOutputID == kAudioObjectUnknown {
                    savedDefaultOutputID = target.id
                }
                suppressRouteChangeUntil = CACurrentMediaTime() + 0.8
                bridgedFromDefault = true
                defaultOutID = builtInID
                usleep(120_000)
                DiagnosticsLog.shared.log("Audio", "Bridged DefaultOutput from \(target.name) (\(target.id)) to built-in (\(builtInID))")
            }
        } else if !isRestart {
            savedDefaultOutputID = kAudioObjectUnknown
        }

        var tempProcID: AudioDeviceIOProcID?
        var selfObjID = resolveSelfProcessObjectID()
        if selfObjID == kAudioObjectUnknown {
            var tmpID: AudioDeviceIOProcID?
            if AudioDeviceCreateIOProcIDWithBlock(&tmpID, target.id, nil, { _, _, _, outOutputData, _ in
                let outB = UnsafeMutableAudioBufferListPointer(outOutputData)
                for b in 0..<outB.count {
                    if let d = outB[b].mData { memset(d, 0, Int(outB[b].mDataByteSize)) }
                }
            }) == noErr, let validTmp = tmpID {
                if AudioDeviceStart(target.id, validTmp) == noErr {
                    tempProcID = validTmp
                    for _ in 0..<25 {
                        selfObjID = resolveSelfProcessObjectID()
                        if selfObjID != kAudioObjectUnknown { break }
                        usleep(10_000)
                    }
                } else {
                    AudioDeviceDestroyIOProcID(target.id, validTmp)
                }
            }
        }

        let cleanupTempProc = {
            if let tmp = tempProcID {
                AudioDeviceStop(target.id, tmp)
                AudioDeviceDestroyIOProcID(target.id, tmp)
                tempProcID = nil
            }
        }

        guard selfObjID != kAudioObjectUnknown else {
            cleanupTempProc()
            os_unfair_lock_lock(&lock)
            _isEnabled = false
            _statusDescription = "無法註冊自身音訊識別 (ProcessObject=0)"
            os_unfair_lock_unlock(&lock)
            notifyStateChanged()
            return
        }

        os_unfair_lock_lock(&lock)
        selfExcluded = true
        didLogCallbackFormat = false
        targetInputBufferCount = targetInBufCount
        os_unfair_lock_unlock(&lock)

        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [selfObjID])
        tapDesc.name = "StarVBridgeOpenEarTap"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .mutedWhenTapped

        var newTapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &newTapID)
        guard tapStatus == noErr, newTapID != kAudioObjectUnknown else {
            cleanupTempProc()
            os_unfair_lock_lock(&lock)
            _isEnabled = false
            _statusDescription = "需授權「系統音訊錄製」權限 (err \(tapStatus))"
            os_unfair_lock_unlock(&lock)
            DiagnosticsLog.shared.log("Audio", "AudioHardwareCreateProcessTap failed: \(tapStatus)", level: .warn)
            notifyStateChanged()
            return
        }

        let needsDriftComp = (target.id != defaultOutID)
        let aggUID = "com.starv.starvbridge.openear.\(UUID().uuidString)"
        let aggDict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "StarVBridge Open-Ear Engine",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceMainSubDeviceKey: target.uid,
            kAudioAggregateDeviceClockDeviceKey: target.uid,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: target.uid]],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapDesc.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: needsDriftComp
                ]
            ],
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceIsPrivateKey: true
        ]

        var newAggID: AudioObjectID = kAudioObjectUnknown
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDict as CFDictionary, &newAggID)
        guard aggStatus == noErr, newAggID != kAudioObjectUnknown else {
            cleanupTempProc()
            AudioHardwareDestroyProcessTap(newTapID)
            os_unfair_lock_lock(&lock)
            _isEnabled = false
            _statusDescription = "建立音訊聚合裝置失敗 (err \(aggStatus))"
            os_unfair_lock_unlock(&lock)
            DiagnosticsLog.shared.log("Audio", "AudioHardwareCreateAggregateDevice failed: \(aggStatus)", level: .error)
            notifyStateChanged()
            return
        }

        var srAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var actualSR: Float64 = 48000.0
        var srSize = UInt32(MemoryLayout<Float64>.size)
        let resolvedSR: Float = (AudioObjectGetPropertyData(newAggID, &srAddr, 0, nil, &srSize, &actualSR) == noErr && actualSR > 8000)
            ? Float(actualSR) : 48000.0
        configureDSP(sampleRate: resolvedSR)

        let inASBD = Self.streamASBDString(newAggID, scope: kAudioDevicePropertyScopeInput)
        let outASBD = Self.streamASBDString(newAggID, scope: kAudioDevicePropertyScopeOutput)

        var procID: AudioDeviceIOProcID?
        let createErr = AudioDeviceCreateIOProcIDWithBlock(&procID, newAggID, nil) { [weak self] _, inInputData, _, outOutputData, _ in
            self?.processAudio(inInputData: inInputData, outOutputData: outOutputData)
        }
        guard createErr == noErr, let validProcID = procID else {
            cleanupTempProc()
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            os_unfair_lock_lock(&lock)
            _isEnabled = false
            _statusDescription = "Audio IOProc 建立失敗 (err \(createErr))"
            os_unfair_lock_unlock(&lock)
            notifyStateChanged()
            return
        }

        let startErr = AudioDeviceStart(newAggID, validProcID)
        cleanupTempProc()
        guard startErr == noErr else {
            AudioDeviceDestroyIOProcID(newAggID, validProcID)
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            os_unfair_lock_lock(&lock)
            _isEnabled = false
            _statusDescription = "啟動空間音訊引擎失敗 (err \(startErr))"
            os_unfair_lock_unlock(&lock)
            notifyStateChanged()
            return
        }

        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "StarVBridge Open-Ear Spatial Audio"
        )
        let summary = "bridged=\(bridgedFromDefault) driftComp=\(needsDriftComp) target=\"\(target.name)\" sr=\(Int(resolvedSR)) in=[\(inASBD)] out=[\(outASBD)]"

        os_unfair_lock_lock(&lock)
        tapID = newTapID
        aggDeviceID = newAggID
        ioProcID = validProcID
        audioActivity = activity
        diagSummary = summary
        targetDeviceName = target.name
        _isEnabled = true
        _statusDescription = "\(_audioMode.title) · \(target.name) (\(Int(resolvedSR))Hz)"
        os_unfair_lock_unlock(&lock)

        installListeners(targetID: target.id)
        DiagnosticsLog.shared.log("Audio", "Started -> \(summary)")
        notifyStateChanged()
    }

    private func stopSync(restoreDefaultOutput: Bool) {
        removeListeners()
        os_unfair_lock_lock(&lock)
        let curAgg = aggDeviceID
        let curTap = tapID
        let curProc = ioProcID
        let curActivity = audioActivity
        let toRestoreDefault = restoreDefaultOutput ? savedDefaultOutputID : kAudioObjectUnknown
        if restoreDefaultOutput {
            savedDefaultOutputID = kAudioObjectUnknown
        }
        aggDeviceID = kAudioObjectUnknown
        tapID = kAudioObjectUnknown
        ioProcID = nil
        audioActivity = nil
        selfExcluded = false
        didLogCallbackFormat = false
        targetInputBufferCount = 0
        _isEnabled = false
        _statusDescription = "未啟用 · Ctrl+Opt+A 開關"
        os_unfair_lock_unlock(&lock)

        if let act = curActivity {
            ProcessInfo.processInfo.endActivity(act)
        }
        if curAgg != kAudioObjectUnknown, let proc = curProc {
            AudioDeviceStop(curAgg, proc)
            AudioDeviceDestroyIOProcID(curAgg, proc)
        }
        if curAgg != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(curAgg)
        }
        if curTap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(curTap)
        }
        if toRestoreDefault != kAudioObjectUnknown {
            Self.setDefaultOutputDevice(toRestoreDefault)
        }
        notifyStateChanged()
    }

    // MARK: - Real-Time CoreAudio DSP Callback (Zero Blocking I/O)

    private func processAudio(
        inInputData: UnsafePointer<AudioBufferList>?,
        outOutputData: UnsafeMutablePointer<AudioBufferList>?
    ) {
        guard let inListPtr = inInputData, let outListPtr = outOutputData else { return }
        let inBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inListPtr))
        let outBuffers = UnsafeMutableAudioBufferListPointer(outListPtr)
        guard !outBuffers.isEmpty, let firstOutData = outBuffers[0].mData else { return }

        let outChannels = Int(outBuffers[0].mNumberChannels)
        let outByteSize = Int(outBuffers[0].mDataByteSize)
        let outFrames = (outBuffers.count == 1)
            ? (outByteSize / (max(1, outChannels) * MemoryLayout<Float>.size))
            : (outByteSize / MemoryLayout<Float>.size)
        guard outFrames > 0 else { return }

        os_unfair_lock_lock(&lock)
        let ready = selfExcluded
        let skipInBufs = targetInputBufferCount
        let mode = _audioMode
        let shouldLog = ready && !didLogCallbackFormat
        if shouldLog { didLogCallbackFormat = true }
        os_unfair_lock_unlock(&lock)

        guard ready else {
            for b in 0..<outBuffers.count {
                if let d = outBuffers[b].mData { memset(d, 0, Int(outBuffers[b].mDataByteSize)) }
            }
            return
        }

        let tapIdx = (skipInBufs < inBuffers.count) ? skipInBufs : 0
        let tapBufCount = max(0, inBuffers.count - tapIdx)

        var inL: UnsafeMutablePointer<Float>?
        var inR: UnsafeMutablePointer<Float>?
        var inStride = 1
        var inFrames = 0
        if tapBufCount >= 1, let inData0 = inBuffers[tapIdx].mData {
            let p0 = inData0.assumingMemoryBound(to: Float.self)
            let inBytes0 = Int(inBuffers[tapIdx].mDataByteSize)
            let ch0 = max(1, Int(inBuffers[tapIdx].mNumberChannels))
            if tapBufCount >= 2, ch0 == 1, let inData1 = inBuffers[tapIdx + 1].mData, inBuffers[tapIdx + 1].mNumberChannels == 1 {
                inL = p0
                inR = inData1.assumingMemoryBound(to: Float.self)
                inStride = 1
                inFrames = min(inBytes0, Int(inBuffers[tapIdx + 1].mDataByteSize)) / MemoryLayout<Float>.size
            } else {
                inL = p0
                inR = (ch0 >= 2) ? p0.advanced(by: 1) : p0
                inStride = ch0
                inFrames = inBytes0 / (ch0 * MemoryLayout<Float>.size)
            }
        }

        if shouldLog {
            let logMsg = "First RT callback: tapIdx=\(tapIdx) inFrames=\(inFrames) outFrames=\(outFrames) outCh=\(outChannels)"
            DiagnosticsLog.shared.log("Audio", logMsg)
        }

        let framesToProcess = min(outFrames, inFrames)
        guard let srcL = inL, let srcR = inR, framesToProcess > 0 else {
            for b in 0..<outBuffers.count {
                if let d = outBuffers[b].mData { memset(d, 0, Int(outBuffers[b].mDataByteSize)) }
            }
            return
        }

        let outIsInterleaved = (outBuffers.count == 1)
        let outPtr0 = firstOutData.assumingMemoryBound(to: Float.self)
        let outPtr1 = (!outIsInterleaved && outBuffers.count >= 2) ? outBuffers[1].mData?.assumingMemoryBound(to: Float.self) : nil

        let targetYaw: Float = (mode == .threeDoF) ? (headTracker?.currentHeadYawRadians() ?? 0.0) : 0.0
        let maxITDSamples: Float = (0.0875 / 343.0) * sampleRate // Woodworth head radius 8.75cm
        let sideWidth: Float = 1.22
        let crossfeedGain: Float = 0.14
        let limiterCeiling: Float = 0.88

        for f in 0..<framesToProcess {
            let rawL = srcL[f * inStride]
            let rawR = srcR[f * inStride]
            let dryL: Float = rawL.isFinite ? rawL : 0.0
            let dryR: Float = rawR.isFinite ? rawR : 0.0

            if wetFade < 1.0 {
                wetFade = min(1.0, wetFade + wetFadeStep)
            }

            // 1. AAC2408 60Hz excursion HPF + 3-band cavity voicing
            var l = airL.process(presenceL.process(lowShelfL.process(hpfL.process(dryL))))
            var r = airR.process(presenceR.process(lowShelfR.process(hpfR.process(dryR))))

            // 2. Open-ear stereo stage: Mid/Side expansion + 650 Hz bs2b crossfeed
            let mid = 0.5 * (l + r)
            let side = 0.5 * (l - r) * sideWidth
            let wideL = mid + side
            let wideR = mid - side

            cfStateL += cfAlpha * (wideL - cfStateL)
            cfStateR += cfAlpha * (wideR - cfStateR)
            l = wideL * (1.0 - crossfeedGain * 0.5) + cfStateR * crossfeedGain
            r = wideR * (1.0 - crossfeedGain * 0.5) + cfStateL * crossfeedGain

            // 3. Optional 3DoF Head-Tracked ITD + ILD + gentle head-shadow (single-path, zero comb-filtering)
            smoothedYaw += (targetYaw - smoothedYaw) * 0.004
            if abs(smoothedYaw) > 0.005 {
                let az = max(-1.2, min(1.2, smoothedYaw))
                let sAz = sin(az)
                // Head turns LEFT (+yaw) -> screen shifts RIGHT -> right ear nearer, left ear slightly delayed & shadowed
                let itdL = max(0.0,  sAz * maxITDSamples * 1.15)
                let itdR = max(0.0, -sAz * maxITDSamples * 1.15)
                delayL.write(l)
                delayR.write(r)
                var tdL = delayL.read(delaySamples: itdL)
                var tdR = delayR.read(delaySamples: itdR)

                let shadowAmt = min(0.35, abs(sAz) * 0.35)
                let filtL = shadowLPFL.process(tdL)
                let filtR = shadowLPFR.process(tdR)
                if sAz > 0 {
                    tdL = tdL * (1.0 - shadowAmt) + filtL * shadowAmt
                } else {
                    tdR = tdR * (1.0 - shadowAmt) + filtR * shadowAmt
                }
                let ildGain = min(0.22, abs(sAz) * 0.22)
                l = tdL * (sAz > 0 ? (1.0 - ildGain) : (1.0 + ildGain * 0.45))
                r = tdR * (sAz < 0 ? (1.0 - ildGain) : (1.0 + ildGain * 0.45))
            } else {
                delayL.write(l)
                delayR.write(r)
            }

            // 4. AW88166 soft-knee tanh peak limiter + click-free fade-in
            l = Self.softLimit(l, ceiling: limiterCeiling)
            r = Self.softLimit(r, ceiling: limiterCeiling)
            let outL = dryL + (l - dryL) * wetFade
            let outR = dryR + (r - dryR) * wetFade

            if outIsInterleaved {
                outPtr0[f * outChannels] = outL
                if outChannels >= 2 { outPtr0[f * outChannels + 1] = outR }
                if outChannels > 2 {
                    for c in 2..<outChannels { outPtr0[f * outChannels + c] = 0 }
                }
            } else {
                outPtr0[f] = outL
                outPtr1?[f] = outR
            }
        }

        if framesToProcess < outFrames {
            if outIsInterleaved {
                for f in framesToProcess..<outFrames {
                    for c in 0..<outChannels { outPtr0[f * outChannels + c] = 0 }
                }
            } else {
                for f in framesToProcess..<outFrames {
                    outPtr0[f] = 0
                    outPtr1?[f] = 0
                }
            }
        }
    }

    @inline(__always)
    private static func softLimit(_ x: Float, ceiling: Float) -> Float {
        guard x.isFinite else { return 0.0 }
        let ax = abs(x)
        if ax <= ceiling { return x }
        let range = 1.0 - ceiling
        let excess = (ax - ceiling) / range
        let limited = ceiling + range * tanh(excess)
        return (x >= 0) ? min(0.98, limited) : max(-0.98, -limited)
    }
}
