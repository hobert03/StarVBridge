import Foundation
import simd

/// 500Hz-optimized 6-axis Madgwick AHRS sensor fusion for StarV View 3DoF.
/// Improvements over the legacy Python 100Hz filter:
/// 1. Fast startup convergence (high initial beta for first ~0.3s, smoothly settling to 0.045 at 500Hz).
/// 2. Adaptive accelerometer gravity-magnitude gating (attenuates beta during vehicle/walking shocks
///    so linear acceleration never tilts the virtual horizon).
/// 3. Full NaN / denormal / degenerate-dt protection.
struct Madgwick6DoF {
    var q0: Float = 1.0
    var q1: Float = 0.0
    var q2: Float = 0.0
    var q3: Float = 0.0

    private let steadyBeta: Float
    private let startupBeta: Float
    private var elapsedTime: Float = 0.0
    private var gravityRef: Float = 0.0

    init(steadyBeta: Float = 0.045, startupBeta: Float = 0.42) {
        self.steadyBeta = steadyBeta
        self.startupBeta = startupBeta
    }

    mutating func reset() {
        q0 = 1.0; q1 = 0.0; q2 = 0.0; q3 = 0.0
        elapsedTime = 0.0
        gravityRef = 0.0
    }

    @inline(__always)
    mutating func update(gyro: SIMD3<Float>, accel: SIMD3<Float>, dt: Float) {
        guard dt > 1e-5, dt < 0.25 else { return }

        let gx = gyro.x, gy = gyro.y, gz = gyro.z
        var qDot1 = 0.5 * (-q1 * gx - q2 * gy - q3 * gz)
        var qDot2 = 0.5 * ( q0 * gx + q2 * gz - q3 * gy)
        var qDot3 = 0.5 * ( q0 * gy - q1 * gz + q3 * gx)
        var qDot4 = 0.5 * ( q0 * gz + q1 * gy - q2 * gx)

        let aNorm = simd_length(accel)
        if aNorm > 1e-5 {
            // Auto-learn unit scale of accelerometer (1.0 g vs 9.81 m/s^2) on first samples
            if gravityRef == 0.0 {
                gravityRef = aNorm
            } else if elapsedTime < 1.0 {
                gravityRef += (aNorm - gravityRef) * 0.02
            }

            // Smooth beta ramp from fast startup convergence -> low-noise steady state
            elapsedTime = min(10.0, elapsedTime + dt)
            let ramp = min(1.0, elapsedTime / 0.35)
            var beta = startupBeta + (steadyBeta - startupBeta) * (ramp * ramp * (3.0 - 2.0 * ramp))

            // Gravity-magnitude gating: reduce accel correction when experiencing >12% shock/acceleration
            if elapsedTime >= 0.35 && gravityRef > 1e-4 {
                let relErr = abs(aNorm - gravityRef) / gravityRef
                if relErr > 0.12 {
                    let gate = max(0.05, 1.0 - (relErr - 0.12) * 3.0)
                    beta *= gate
                }
            }

            let invA = 1.0 / aNorm
            let ax = accel.x * invA
            let ay = accel.y * invA
            let az = accel.z * invA

            let _2q0 = 2.0 * q0
            let _2q1 = 2.0 * q1
            let _2q2 = 2.0 * q2
            let _2q3 = 2.0 * q3
            let _4q0 = 4.0 * q0
            let _4q1 = 4.0 * q1
            let _4q2 = 4.0 * q2
            let _8q1 = 8.0 * q1
            let _8q2 = 8.0 * q2
            let q0q0 = q0 * q0
            let q1q1 = q1 * q1
            let q2q2 = q2 * q2
            let q3q3 = q3 * q3

            var s0 = _4q0 * q2q2 + _2q2 * ax + _4q0 * q1q1 - _2q1 * ay
            var s1 = _4q1 * q3q3 - _2q3 * ax + 4.0 * q0q0 * q1 - _2q0 * ay - _4q1 + _8q1 * q1q1 + _8q1 * q2q2 + _4q1 * az
            var s2 = 4.0 * q0q0 * q2 + _2q0 * ax + _4q2 * q3q3 - _2q3 * ay - _4q2 + _8q2 * q1q1 + _8q2 * q2q2 + _4q2 * az
            var s3 = 4.0 * q1q1 * q3 - _2q1 * ax + 4.0 * q2q2 * q3 - _2q2 * ay

            let sNormSq = s0 * s0 + s1 * s1 + s2 * s2 + s3 * s3
            if sNormSq > 1e-18 {
                let invS = 1.0 / sqrt(sNormSq)
                s0 *= invS; s1 *= invS; s2 *= invS; s3 *= invS
                qDot1 -= beta * s0
                qDot2 -= beta * s1
                qDot3 -= beta * s2
                qDot4 -= beta * s3
            }
        }

        q0 += qDot1 * dt
        q1 += qDot2 * dt
        q2 += qDot3 * dt
        q3 += qDot4 * dt

        let qNormSq = q0 * q0 + q1 * q1 + q2 * q2 + q3 * q3
        guard qNormSq > 1e-12, qNormSq.isFinite else {
            reset()
            return
        }
        let invQ = 1.0 / sqrt(qNormSq)
        q0 *= invQ
        q1 *= invQ
        q2 *= invQ
        q3 *= invQ
    }

    var quaternion: SIMD4<Float> {
        SIMD4<Float>(q0, q1, q2, q3)
    }

    /// Returns (yaw, pitch, roll) in degrees.
    func eulerDegrees() -> SIMD3<Float> {
        let roll = atan2(2.0 * (q0 * q1 + q2 * q3), 1.0 - 2.0 * (q1 * q1 + q2 * q2)) * 180.0 / .pi
        let sinp = max(-1.0, min(1.0, 2.0 * (q0 * q2 - q3 * q1)))
        let pitch = asin(sinp) * 180.0 / .pi
        let yaw = atan2(2.0 * (q0 * q3 + q1 * q2), 1.0 - 2.0 * (q2 * q2 + q3 * q3)) * 180.0 / .pi
        return SIMD3<Float>(yaw, pitch, roll)
    }
}
