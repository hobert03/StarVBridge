import Foundation
import QuartzCore
import simd
import os

/// Native Swift + IOKit 500Hz USB IMU Driver for MEIZU / MYVU StarV View AR Glasses.
/// Fully replaces `mac_starv_imu.py` (zero Python, zero libusb).
///
/// Key RayNeo + 500Hz optimizations:
/// - Exclusive IMU endpoint locking (eliminates dual-endpoint Madgwick race conditions).
/// - 500Hz-scaled initial stationary gyro bias calibration (0.4s tight stationary dwell).
/// - Continuous dt-normalized online adaptive gyro bias EMA tracking + stationary noise deadband.
/// - Sequence-byte packet drop telemetry & real-time measured Hz reporting.
/// - Live frequency switching (500Hz / 200Hz / 100Hz) & manual recalibration without USB reconnect.
final class StarVNativeIMU: @unchecked Sendable {
    typealias SampleCallback = @Sendable (_ quaternion: SIMD4<Float>, _ calibratedGyro: SIMD3<Float>, _ eulerDeg: SIMD3<Float>) -> Void

    private var lock = os_unfair_lock_s()
    private var driver: OpaquePointer?
    private var retainedSelf: Unmanaged<StarVNativeIMU>?

    private let filterVID: UInt16
    private let filterPID: UInt16
    private let onSample: SampleCallback?

    // IMU fusion & calibration state (mutated exclusively on the single IOKit RunLoop thread)
    private var ahrs = Madgwick6DoF(steadyBeta: 0.045, startupBeta: 0.42)
    private var activeEndpoint: UInt8 = 0
    private var lastHardwareTsUs: UInt64 = 0
    private var hasLastTs: Bool = false
    private var lastMonotonicTime: CFTimeInterval = 0
    private var lastSeq: UInt8 = 0
    private var hasLastSeq: Bool = false

    private var calibrated: Bool = false
    private var calibSum = SIMD3<Double>.zero
    private var calibCount: Int = 0
    private var gyroBias = SIMD3<Float>.zero
    private var stationaryCount: Int = 0
    private var recalibrateRequested: Bool = false

    // Rate measurement window
    private var rateWindowStart: CFTimeInterval = 0
    private var rateWindowPackets: UInt64 = 0
    private var totalPackets: UInt64 = 0

    // Shared telemetry protected by lock
    private var _targetFreq: IMUTargetFrequency
    private var _telemetry = IMUTelemetrySnapshot()

    init(
        filterVID: UInt16 = 0,
        filterPID: UInt16 = 0,
        initialFrequency: IMUTargetFrequency = .hz500,
        onSample: SampleCallback? = nil
    ) {
        self.filterVID = filterVID
        self.filterPID = filterPID
        self._targetFreq = initialFrequency
        self.onSample = onSample
        self._telemetry.targetHz = initialFrequency.rawValue
    }

    deinit {
        stop()
    }

    var targetFrequency: IMUTargetFrequency {
        os_unfair_lock_lock(&lock)
        let f = _targetFreq
        os_unfair_lock_unlock(&lock)
        return f
    }

    func telemetrySnapshot() -> IMUTelemetrySnapshot {
        os_unfair_lock_lock(&lock)
        let snap = _telemetry
        os_unfair_lock_unlock(&lock)
        return snap
    }

    func start() {
        os_unfair_lock_lock(&lock)
        if driver != nil {
            os_unfair_lock_unlock(&lock)
            return
        }
        let unmanaged = Unmanaged.passRetained(self)
        self.retainedSelf = unmanaged
        let ctx = unmanaged.toOpaque()
        os_unfair_lock_unlock(&lock)

        let packetCB: StarVPacketCallback = { ctx, epAddr, dataPtr, length in
            guard let ctx = ctx else { return }
            let me = Unmanaged<StarVNativeIMU>.fromOpaque(ctx).takeUnretainedValue()
            me.handleRawPacket(endpoint: epAddr, ptr: dataPtr, length: length)
        }

        let stateCB: StarVStateCallback = { ctx, connected, infoPtr, msgPtr in
            guard let ctx = ctx else { return }
            let me = Unmanaged<StarVNativeIMU>.fromOpaque(ctx).takeUnretainedValue()
            let msg = String(cString: msgPtr)
            let info = infoPtr?.pointee
            me.handleUSBState(connected: connected, info: info, message: msg)
        }

        let logCB: StarVLogCallback = { _, msgPtr in
            DiagnosticsLog.shared.log("USB-IMU", String(cString: msgPtr))
        }

        guard let drv = starv_usb_create(filterVID, filterPID, ctx, packetCB, stateCB, logCB) else {
            DiagnosticsLog.shared.log("USB-IMU", "Failed to allocate StarVUSBDriver", level: .error)
            os_unfair_lock_lock(&lock)
            retainedSelf?.release()
            retainedSelf = nil
            os_unfair_lock_unlock(&lock)
            return
        }

        os_unfair_lock_lock(&lock)
        self.driver = drv
        os_unfair_lock_unlock(&lock)

        if !starv_usb_start(drv) {
            DiagnosticsLog.shared.log("USB-IMU", "Failed to start StarVUSBDriver RunLoop thread", level: .error)
            stop()
        }
    }

    func stop() {
        os_unfair_lock_lock(&lock)
        let drv = driver
        driver = nil
        let ret = retainedSelf
        retainedSelf = nil
        os_unfair_lock_unlock(&lock)

        if let drv = drv {
            // Gracefully disable IMU stream before closing USB interfaces
            sendCommand(driver: drv, packet: StarVProtocol.buildOpenHIDDataPacket(enable: false))
            sendCommand(driver: drv, packet: StarVProtocol.buildSetIMUPacket(enable: false))
            starv_usb_destroy(drv)
        }
        ret?.release()
    }

    func rescan() {
        os_unfair_lock_lock(&lock)
        let drv = driver
        os_unfair_lock_unlock(&lock)
        if let drv = drv {
            DiagnosticsLog.shared.log("USB-IMU", "Manual USB rescan requested")
            starv_usb_rescan(drv)
        }
    }

    func setTargetFrequency(_ freq: IMUTargetFrequency) {
        os_unfair_lock_lock(&lock)
        _targetFreq = freq
        _telemetry.targetHz = freq.rawValue
        let drv = driver
        let isConn = _telemetry.connected
        os_unfair_lock_unlock(&lock)

        if isConn, let drv = drv {
            let ok = sendCommand(driver: drv, packet: StarVProtocol.buildSetIMUFrequencyPacket(freqHz: freq.hz))
            DiagnosticsLog.shared.log("USB-IMU", "Switched IMU frequency to \(freq.title) (ok=\(ok))")
        }
    }

    func requestRecalibration() {
        os_unfair_lock_lock(&lock)
        recalibrateRequested = true
        _telemetry.calibrated = false
        _telemetry.calibProgress = 0
        os_unfair_lock_unlock(&lock)
        DiagnosticsLog.shared.log("USB-IMU", "Gyro bias recalibration requested — hold glasses still for ~0.4s")
    }

    static func listUSBDevices() -> String {
        var buf = [CChar](repeating: 0, count: 8192)
        let written = starv_usb_list_devices(&buf, buf.count)
        guard written > 0 else { return "  (No USB devices found)\n" }
        return String(cString: buf)
    }

    // MARK: - USB State & Init Handshake (IOKit RunLoop Thread)

    @discardableResult
    private func sendCommand(driver drv: OpaquePointer, packet: [UInt8]) -> Bool {
        return packet.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return false }
            return starv_usb_write(drv, base, buf.count) == Int32(buf.count)
        }
    }

    private func resetFusionState() {
        ahrs.reset()
        activeEndpoint = 0
        hasLastTs = false
        lastHardwareTsUs = 0
        lastMonotonicTime = 0
        hasLastSeq = false
        lastSeq = 0
        calibrated = false
        calibSum = .zero
        calibCount = 0
        gyroBias = .zero
        stationaryCount = 0
        rateWindowStart = CACurrentMediaTime()
        rateWindowPackets = 0
        totalPackets = 0
    }

    private func handleUSBState(connected: Bool, info: StarVUSBDeviceInfo?, message: String) {
        if connected, let info = info {
            resetFusionState()

            os_unfair_lock_lock(&lock)
            let drv = driver
            let freq = _targetFreq
            os_unfair_lock_unlock(&lock)

            let prod = withUnsafePointer(to: info.product_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: 128) { String(cString: $0) }
            }
            let mfg = withUnsafePointer(to: info.manufacturer_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: 128) { String(cString: $0) }
            }
            let transportStr: String
            switch info.transport {
            case STARV_TRANSPORT_IOKIT_USB_ASYNC: transportStr = "IOKit USB Async"
            case STARV_TRANSPORT_IOKIT_HID:       transportStr = "IOKit HID"
            default:                              transportStr = "Unknown"
            }

            if let drv = drv {
                let ok1 = sendCommand(driver: drv, packet: StarVProtocol.buildSetIMUPacket(enable: true))
                let ok2 = sendCommand(driver: drv, packet: StarVProtocol.buildOpenHIDDataPacket(enable: true))
                let ok3 = sendCommand(driver: drv, packet: StarVProtocol.buildSetIMUFrequencyPacket(freqHz: freq.hz))
                DiagnosticsLog.shared.log(
                    "USB-IMU",
                    String(format: "Handshake VID=0x%04x PID=0x%04x [%@] set_imu=%@ open_hid=%@ freq(%dHz)=%@",
                           info.vendor_id, info.product_id, transportStr,
                           ok1 ? "OK" : "FAIL", ok2 ? "OK" : "FAIL", freq.rawValue, ok3 ? "OK" : "FAIL")
                )
            }

            let devLabel = String(format: "%@ %@ (0x%04x:0x%04x)", mfg, prod, info.vendor_id, info.product_id)
                .trimmingCharacters(in: .whitespaces)

            os_unfair_lock_lock(&lock)
            _telemetry.connected = true
            _telemetry.sourceLabel = "原生 USB IMU · \(freq.title)"
            _telemetry.transportLabel = transportStr
            _telemetry.deviceLabel = devLabel
            _telemetry.targetHz = freq.rawValue
            _telemetry.packetCount = 0
            _telemetry.droppedPackets = 0
            _telemetry.measuredHz = 0
            _telemetry.calibrated = false
            _telemetry.calibProgress = 0
            os_unfair_lock_unlock(&lock)
        } else {
            resetFusionState()
            os_unfair_lock_lock(&lock)
            _telemetry.connected = false
            _telemetry.sourceLabel = message
            _telemetry.transportLabel = "未連接"
            _telemetry.activeEndpoint = 0
            _telemetry.measuredHz = 0
            _telemetry.calibrated = false
            _telemetry.calibProgress = 0
            os_unfair_lock_unlock(&lock)
        }
    }

    // MARK: - 500Hz Hot-Path Packet Processing (IOKit RunLoop Thread)

    private func handleRawPacket(endpoint: UInt8, ptr: UnsafePointer<UInt8>, length: Int) {
        guard let pkt = StarVProtocol.parseIMUPacket(ptr: ptr, length: length) else { return }

        // Claim exclusive IMU ownership on the first endpoint delivering valid IMU packets
        // (prevents multiple IN endpoints 0x83 / 0x85 from racing two Madgwick filters).
        if activeEndpoint == 0 {
            activeEndpoint = endpoint
            DiagnosticsLog.shared.log("USB-IMU", String(format: "Locked exclusive IMU stream on EP 0x%02x", endpoint))
        } else if activeEndpoint != endpoint {
            return
        }

        // Check manual recalibration trigger
        os_unfair_lock_lock(&lock)
        let wantRecalib = recalibrateRequested
        if wantRecalib { recalibrateRequested = false }
        let currentTargetHz = _targetFreq.rawValue
        os_unfair_lock_unlock(&lock)

        if wantRecalib {
            calibrated = false
            calibSum = .zero
            calibCount = 0
            stationaryCount = 0
        }

        // Track sequence drops (8-bit rolling seq)
        var droppedDelta: UInt64 = 0
        if hasLastSeq {
            let expected = lastSeq &+ 1
            if pkt.seq != expected {
                let diff = pkt.seq &- expected
                if diff > 0 && diff < 64 {
                    droppedDelta = UInt64(diff)
                }
            }
        }
        lastSeq = pkt.seq
        hasLastSeq = true

        // Compute dt from hardware microsecond timestamp with monotonic fallback on wrap/glitch
        let nowMono = CACurrentMediaTime()
        var dt: Float = 1.0 / Float(max(50, currentTargetHz))
        if hasLastTs {
            if pkt.timestampUs > lastHardwareTsUs {
                let hwDt = Double(pkt.timestampUs - lastHardwareTsUs) * 1e-6
                if hwDt >= 0.0002 && hwDt <= 0.1 {
                    dt = Float(hwDt)
                } else if lastMonotonicTime > 0 {
                    dt = Float(min(0.05, max(0.0005, nowMono - lastMonotonicTime)))
                }
            } else if lastMonotonicTime > 0 {
                dt = Float(min(0.05, max(0.0005, nowMono - lastMonotonicTime)))
            }
        }
        lastHardwareTsUs = pkt.timestampUs
        hasLastTs = true
        lastMonotonicTime = nowMono

        // 500Hz-scaled stationary gyro bias calibration & online thermal drift compensation
        let rawGyro = pkt.gyro
        let rawMagSq = simd_length_squared(rawGyro)
        let targetCalibSamples = max(40, Int(0.40 * Float(currentTargetHz))) // 200 samples @ 500Hz = 0.4s
        let targetStationaryDwell = max(25, Int(0.25 * Float(currentTargetHz))) // 125 samples @ 500Hz = 0.25s

        if !calibrated {
            // Tight stationary threshold (~2 deg/s) so head motion never corrupts initial bias
            if rawMagSq < 0.0012 {
                calibSum += SIMD3<Double>(Double(rawGyro.x), Double(rawGyro.y), Double(rawGyro.z))
                calibCount += 1
                if calibCount >= targetCalibSamples {
                    let inv = 1.0 / Double(calibCount)
                    gyroBias = SIMD3<Float>(
                        Float(calibSum.x * inv),
                        Float(calibSum.y * inv),
                        Float(calibSum.z * inv)
                    )
                    calibrated = true
                    DiagnosticsLog.shared.log(
                        "USB-IMU",
                        String(format: "Gyro bias calibrated (%d samples): (%.5f, %.5f, %.5f) rad/s",
                               calibCount, gyroBias.x, gyroBias.y, gyroBias.z)
                    )
                }
            } else {
                calibCount = 0
                calibSum = .zero
            }
        } else {
            // Continuous online adaptive gyro bias tracking when glasses rest stationary
            let corr = rawGyro - gyroBias
            if simd_length_squared(corr) < 0.0005 {
                stationaryCount += 1
                if stationaryCount >= targetStationaryDwell {
                    // dt-normalized time constant (~2.0s EMA)
                    let ema = 1.0 - exp(-dt / 2.0)
                    gyroBias += (rawGyro - gyroBias) * ema
                }
            } else {
                stationaryCount = 0
            }
        }

        var calGyro = rawGyro - gyroBias
        // Suppress residual stationary sensor white noise (< ~0.23 deg/s) to eliminate yaw creep
        if calibrated && simd_length_squared(calGyro) < 0.000016 {
            calGyro = .zero
        }

        ahrs.update(gyro: calGyro, accel: pkt.accel, dt: dt)
        let q = ahrs.quaternion
        let euler = ahrs.eulerDegrees()

        // Deliver zero-latency sample to 3DoF HeadTracker
        onSample?(q, calGyro, euler)

        // Update measured Hz & telemetry snapshot (~every 0.35s for rate, every 4 packets for UI)
        totalPackets &+= 1
        rateWindowPackets &+= 1
        let elapsed = nowMono - rateWindowStart
        var measuredHzUpdate: Double?
        if elapsed >= 0.35 {
            measuredHzUpdate = Double(rateWindowPackets) / elapsed
            rateWindowStart = nowMono
            rateWindowPackets = 0
        }

        let needTelemetryWrite = (measuredHzUpdate != nil) || (droppedDelta > 0) || ((totalPackets & 3) == 0)
        if needTelemetryWrite {
            let progress = calibrated ? 1.0 : min(0.99, Float(calibCount) / Float(targetCalibSamples))
            os_unfair_lock_lock(&lock)
            _telemetry.activeEndpoint = activeEndpoint
            _telemetry.packetCount = totalPackets
            _telemetry.droppedPackets &+= droppedDelta
            if let hz = measuredHzUpdate {
                _telemetry.measuredHz = hz
            }
            _telemetry.calibrated = calibrated
            _telemetry.calibProgress = progress
            _telemetry.gyroBias = gyroBias
            _telemetry.eulerDeg = euler
            _telemetry.quaternion = q
            os_unfair_lock_unlock(&lock)
        }
    }
}
