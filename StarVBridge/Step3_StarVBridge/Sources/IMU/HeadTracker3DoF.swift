import Foundation
import QuartzCore
import simd
import Darwin
import os

@inline(__always)
func shortestSlerp(_ from: simd_quatf, _ to: simd_quatf, t: Float) -> simd_quatf {
    let clampedT = max(0.0, min(1.0, t))
    let dot = simd_dot(from, to)
    let target = dot < 0 ? simd_quatf(vector: -to.vector) : to
    if abs(dot) > 0.9995 {
        return simd_normalize(simd_quatf(vector: from.vector + clampedT * (target.vector - from.vector)))
    }
    return simd_normalize(simd_slerp(from, target, clampedT))
}

/// Unified 3DoF Head Tracker for StarV View (refactored + upgraded from RayNeo Pocket TV 2 HeadTracker3DoF.kt).
///
/// Key upgrades:
/// - Accepts direct 500Hz native USB IMU quaternions + calibrated angular velocity (zero UDP hop latency).
/// - 500Hz predictive lead-time compensation (`q_pred = q * exp(0.5 * ω * t_lead)`) to eliminate motion-to-photon lag.
/// - RayNeo-tuned micro-vibration deadzones (0.03° Smooth / 0.35° Vehicle) + Hermite smoothstep velocity-adaptive SLERP.
/// - Supports both Yaw-only recenter and Reclined Pitch+Yaw recenter ("躺平模式").
/// - Optional UDP 127.0.0.1:29555 fallback listener (auto-yields whenever native USB IMU is streaming).
final class HeadTracker3DoF: @unchecked Sendable {
    private var lock = os_unfair_lock_s()

    private var latestCameraQuat = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var latestCamAngularVel = SIMD3<Float>.zero // rad/s in camera coordinates
    private var centerQuat = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var targetCenterQuat = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var deadzoneQuat = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var smoothedRelQuat = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)

    private var hasReceived = false
    private var lastNativeTime: CFTimeInterval = 0
    private var lastUDPTime: CFTimeInterval = 0
    private var lastFrameTime: CFTimeInterval = 0

    // Settings
    private var _stabilizationMode: StabilizationMode = .smooth
    private var _smoothness: Float = 0.55
    private var _lockHorizonRoll: Bool = false
    private var _vehicleYawFollow: Bool = false
    private var _pitchRecenterEnabled: Bool = false
    private var _predictionLeadMs: Float = 8.0

    // Optional UDP fallback listener
    private var udpRunning = false
    private var udpSockFD: Int32 = -1
    private let udpPort: UInt16

    init(udpPort: UInt16 = IMUMapping.udpPort) {
        self.udpPort = udpPort
    }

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

    var pitchRecenterEnabled: Bool {
        get { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return _pitchRecenterEnabled }
        set { os_unfair_lock_lock(&lock); _pitchRecenterEnabled = newValue; os_unfair_lock_unlock(&lock) }
    }

    var predictionLeadMs: Float {
        get { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return _predictionLeadMs }
        set { os_unfair_lock_lock(&lock); _predictionLeadMs = max(0, min(18, newValue)); os_unfair_lock_unlock(&lock) }
    }

    var isReceivingNative: Bool {
        os_unfair_lock_lock(&lock)
        let active = hasReceived && (CACurrentMediaTime() - lastNativeTime < 0.8)
        os_unfair_lock_unlock(&lock)
        return active
    }

    var isReceivingUDP: Bool {
        os_unfair_lock_lock(&lock)
        let now = CACurrentMediaTime()
        let active = hasReceived && (now - lastNativeTime >= 0.8) && (now - lastUDPTime < 1.0)
        os_unfair_lock_unlock(&lock)
        return active
    }

    var isReceiving: Bool {
        os_unfair_lock_lock(&lock)
        let now = CACurrentMediaTime()
        let active = hasReceived && ((now - lastNativeTime < 0.8) || (now - lastUDPTime < 1.0))
        os_unfair_lock_unlock(&lock)
        return active
    }

    func applyPreset(_ mode: StabilizationMode) {
        os_unfair_lock_lock(&lock)
        _stabilizationMode = mode
        switch mode {
        case .standard:
            _smoothness = 0.25
            _lockHorizonRoll = false
            _vehicleYawFollow = false
        case .smooth:
            _smoothness = 0.55
            _lockHorizonRoll = false
            _vehicleYawFollow = false
        case .vehicle:
            _smoothness = 0.72
            _lockHorizonRoll = true
            _vehicleYawFollow = true
        case .zeroDoF:
            break
        }
        os_unfair_lock_unlock(&lock)
    }

    // MARK: - Coordinate Mapping

    @inline(__always)
    private static func mapIMUToCamera(_ q: simd_quatf) -> simd_quatf {
        let comps = [q.imag.x, q.imag.y, q.imag.z]
        let cx = comps[IMUMapping.camXFromIMUAxis] * IMUMapping.camXSign
        let cy = comps[IMUMapping.camYFromIMUAxis] * IMUMapping.camYSign
        let cz = comps[IMUMapping.camZFromIMUAxis] * IMUMapping.camZSign
        return simd_normalize(simd_quatf(ix: cx, iy: cy, iz: cz, r: q.real))
    }

    @inline(__always)
    private static func mapIMUGyroToCamera(_ g: SIMD3<Float>) -> SIMD3<Float> {
        let comps = [g.x, g.y, g.z]
        return SIMD3<Float>(
            comps[IMUMapping.camXFromIMUAxis] * IMUMapping.camXSign,
            comps[IMUMapping.camYFromIMUAxis] * IMUMapping.camYSign,
            comps[IMUMapping.camZFromIMUAxis] * IMUMapping.camZSign
        )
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

    /// Removes local roll around forward axis so bumpy swaying or reclined viewing stays level.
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

    /// Extracts roll-free Yaw + Pitch reference for reclined / lying-down recentering.
    private static func extractYawPitchQuat(_ q: simd_quatf) -> simd_quatf {
        return removeRoll(q)
    }

    // MARK: - 500Hz Native IMU Ingestion

    func onNativeIMU(quaternion: SIMD4<Float>, calibratedGyro: SIMD3<Float>) {
        guard quaternion.x.isFinite, quaternion.y.isFinite, quaternion.z.isFinite, quaternion.w.isFinite else { return }
        let rawQ = simd_normalize(simd_quatf(ix: quaternion.y, iy: quaternion.z, iz: quaternion.w, r: quaternion.x))
        let camQ = Self.mapIMUToCamera(rawQ)
        let camOmega = Self.mapIMUGyroToCamera(calibratedGyro)
        let now = CACurrentMediaTime()

        os_unfair_lock_lock(&lock)
        latestCameraQuat = camQ
        latestCamAngularVel = camOmega
        lastNativeTime = now
        if !hasReceived {
            let ref = _pitchRecenterEnabled ? Self.extractYawPitchQuat(camQ) : Self.extractYawQuat(camQ)
            centerQuat = ref
            targetCenterQuat = ref
            hasReceived = true
            os_unfair_lock_unlock(&lock)
            DiagnosticsLog.shared.log("3DoF", "Locked first native 500Hz IMU frame -> auto-centered")
            return
        }
        os_unfair_lock_unlock(&lock)
    }

    // MARK: - Recenter & Readout

    func recenter(includePitch: Bool? = nil) {
        os_unfair_lock_lock(&lock)
        let usePitch = includePitch ?? _pitchRecenterEnabled
        targetCenterQuat = usePitch
            ? Self.extractYawPitchQuat(latestCameraQuat)
            : Self.extractYawQuat(latestCameraQuat)
        os_unfair_lock_unlock(&lock)
        DiagnosticsLog.shared.log("3DoF", usePitch ? "Full Yaw+Pitch recentered (躺平模式)" : "Yaw recentered (smooth transition)")
    }

    func currentHeadYawRadians() -> Float {
        os_unfair_lock_lock(&lock)
        let mode = _stabilizationMode
        let q = smoothedRelQuat
        os_unfair_lock_unlock(&lock)
        if mode == .zeroDoF { return 0.0 }
        let fwd = q.act(SIMD3<Float>(0, 0, -1))
        return atan2(-fwd.x, -fwd.z)
    }

    /// Computes smoothed, predicted 3DoF camera view matrix for Metal rendering at any refresh rate (60/90/120Hz).
    func viewMatrix() -> simd_float4x4 {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(&lock)
        let dt = lastFrameTime > 0 ? Float(min(0.05, max(0.0005, now - lastFrameTime))) : Float(1.0 / 120.0)
        lastFrameTime = now

        let mode = _stabilizationMode
        if mode == .zeroDoF {
            os_unfair_lock_unlock(&lock)
            return matrix_identity_float4x4
        }

        let smooth = _smoothness
        let rollLocked = _lockHorizonRoll
        let yawFollow = _vehicleYawFollow
        let usePitchRef = _pitchRecenterEnabled
        let leadSec = _predictionLeadMs * 0.001
        let ageSec = Float(max(0.0, min(0.02, now - lastNativeTime)))
        let isNativeFresh = (now - lastNativeTime < 0.1)
        var camQ = latestCameraQuat
        let omega = latestCamAngularVel

        // 0. 500Hz Predictive Head Tracking (Motion-to-Photon Latency Compensation)
        // Extrapolate along body-frame angular velocity by (sampleAge + leadSec), capped to <= 4 deg
        if isNativeFresh && leadSec > 0.0001 && mode != .vehicle {
            let totalPredSec = min(0.024, ageSec + leadSec)
            let speed = simd_length(omega)
            if speed > 0.02 && speed < 12.0 { // ignore stationary noise (<1.1 deg/s) and spikes
                let angle = min(4.0 * .pi / 180.0, speed * totalPredSec)
                let axis = omega / speed
                let deltaQ = simd_quatf(angle: angle, axis: axis)
                camQ = simd_normalize(camQ * deltaQ)
            }
        }

        // 1. Optional gentle vehicle yaw follow (slowly brings screen back during car/train turns)
        if yawFollow {
            let liveRef = usePitchRef ? Self.extractYawPitchQuat(camQ) : Self.extractYawQuat(camQ)
            let followAlpha = 1.0 - pow(1.0 - 0.009, dt * 60.0)
            targetCenterQuat = shortestSlerp(targetCenterQuat, liveRef, t: followAlpha)
        }

        // 2. Smooth recenter transition
        let recenterAlpha = 1.0 - pow(1.0 - 0.20, dt * 60.0)
        centerQuat = shortestSlerp(centerQuat, targetCenterQuat, t: recenterAlpha)

        // 3. Relative orientation + optional horizon roll lock
        var relTarget = simd_normalize(simd_inverse(centerQuat) * camQ)
        if rollLocked {
            relTarget = Self.removeRoll(relTarget)
        }

        // 4. RayNeo-tuned micro-vibration deadzone
        let deadzoneRad: Float
        switch mode {
        case .standard: deadzoneRad = 0.0
        case .smooth:   deadzoneRad = 0.03 * .pi / 180.0
        case .vehicle:  deadzoneRad = 0.35 * .pi / 180.0
        case .zeroDoF:  deadzoneRad = 0.0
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

        // 5. RayNeo Hermite smoothstep velocity-adaptive SLERP (rock-steady when still, crisp on head turn)
        let dotVal = abs(simd_dot(smoothedRelQuat, relTarget))
        let diffAngle = 2.0 * acos(min(1.0, dotVal))

        let baseMinAlpha: Float
        let baseMaxAlpha: Float
        switch mode {
        case .standard:
            baseMinAlpha = 0.55 - smooth * 0.25
            baseMaxAlpha = 0.95
        case .smooth:
            baseMinAlpha = 0.28 - smooth * 0.12
            baseMaxAlpha = 0.88 - smooth * 0.10
        case .vehicle:
            baseMinAlpha = 0.16 - smooth * 0.06
            baseMaxAlpha = 0.68 - smooth * 0.16
        case .zeroDoF:
            baseMinAlpha = 1.0
            baseMaxAlpha = 1.0
        }

        let rawFactor = min(1.0, diffAngle / (6.0 * .pi / 180.0))
        let speedFactor = rawFactor * rawFactor * (3.0 - 2.0 * rawFactor)
        let alphaPer60Hz = baseMinAlpha + (baseMaxAlpha - baseMinAlpha) * speedFactor
        let dtAlpha = 1.0 - pow(1.0 - max(0.04, min(0.985, alphaPer60Hz)), dt * 60.0)

        smoothedRelQuat = shortestSlerp(smoothedRelQuat, relTarget, t: dtAlpha)
        let outQ = smoothedRelQuat
        os_unfair_lock_unlock(&lock)

        let qView = IMUMapping.invertCameraRotation ? simd_inverse(outQ) : outQ
        return simd_matrix4x4(qView)
    }

    // MARK: - Optional UDP Fallback Listener (Backward Compatibility with External Tools / CLI)

    func startUDPFallback() {
        os_unfair_lock_lock(&lock)
        if udpRunning {
            os_unfair_lock_unlock(&lock)
            return
        }
        udpRunning = true
        os_unfair_lock_unlock(&lock)

        let listenPort = self.udpPort
        Thread.detachNewThread { [weak self] in
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            guard fd >= 0 else { return }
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
                close(fd)
                return
            }

            if let self = self {
                os_unfair_lock_lock(&self.lock)
                self.udpSockFD = fd
                os_unfair_lock_unlock(&self.lock)
            }
            DiagnosticsLog.shared.log("3DoF", "UDP fallback ready on 127.0.0.1:\(listenPort) (auto-yields to native USB)")

            var buf = [Float](repeating: 0, count: 4)
            while let self = self {
                os_unfair_lock_lock(&self.lock)
                let stillRunning = self.udpRunning
                os_unfair_lock_unlock(&self.lock)
                if !stillRunning { break }

                let n = recv(fd, &buf, 16, 0)
                if n == 16 {
                    guard buf[0].isFinite, buf[1].isFinite, buf[2].isFinite, buf[3].isFinite else { continue }
                    let now = CACurrentMediaTime()
                    os_unfair_lock_lock(&self.lock)
                    // Native USB always takes priority
                    if now - self.lastNativeTime < 0.8 {
                        os_unfair_lock_unlock(&self.lock)
                        continue
                    }
                    let rawQ = simd_normalize(simd_quatf(ix: buf[1], iy: buf[2], iz: buf[3], r: buf[0]))
                    let camQ = Self.mapIMUToCamera(rawQ)
                    self.latestCameraQuat = camQ
                    self.latestCamAngularVel = .zero
                    self.lastUDPTime = now
                    if !self.hasReceived {
                        let ref = self._pitchRecenterEnabled ? Self.extractYawPitchQuat(camQ) : Self.extractYawQuat(camQ)
                        self.centerQuat = ref
                        self.targetCenterQuat = ref
                        self.hasReceived = true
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

    func stopUDPFallback() {
        os_unfair_lock_lock(&lock)
        udpRunning = false
        let fd = udpSockFD
        udpSockFD = -1
        os_unfair_lock_unlock(&lock)
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }
}
