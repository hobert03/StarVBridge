import Foundation
import simd

// MARK: - StarV View Optical & Axis Mapping Constants
// Confirmed against libmonado-service.so (view_hid_imu_callback / q_mount = q_x(-90 deg))
// and RayNeo Pocket TV 2 (Android_PocketTV2/imu/HeadTracker3DoF.kt).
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

enum ViewConfig {
    /// StarV View (XGG010C) native optical horizontal FOV from libmonado-service.so: 0.759218 rad = 43.5 deg
    static let nativeHFOVDegrees: Float = 43.5
    /// Matching 16:9 vertical FOV for 1:1 optical spatial lock: 2 * atan(tan(43.5°/2) * 9/16) = 25.297°
    static let nativeVFOVDegrees: Float = 25.297
    static let quadHeight: Float = 1.0
    static let defaultQuadDistance: Float = 2.55
    static let preferredExternalNames = ["XGG", "StarV", "MYVU", "View"]

    static func vfovDegrees(forHFOVDegrees hfovDeg: Float, aspect: Float = 16.0 / 9.0) -> Float {
        let halfH = hfovDeg * .pi / 360.0
        let halfV = atan(tan(halfH) / max(0.5, aspect))
        return halfV * 360.0 / .pi
    }
}

// MARK: - Display, Stabilization, Frequency & Audio Modes
enum DisplayMode: Int, CaseIterable, Identifiable {
    case single16x9 = 1
    case single21x9 = 2
    case triple16x9 = 3

    var id: Int { rawValue }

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
            return [
                ("StarV Left",   1920, 1080,  41.5),
                ("StarV Center", 1920, 1080,   0.0),
                ("StarV Right",  1920, 1080, -41.5),
            ]
        }
    }
}

enum StabilizationMode: Int, CaseIterable, Identifiable {
    case standard = 0
    case smooth = 1
    case vehicle = 2
    case zeroDoF = 3

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .standard: return "標準 3DoF"
        case .smooth:   return "防抖平滑"
        case .vehicle:  return "防暈車浪"
        case .zeroDoF:  return "0 DoF 固定"
        }
    }

    var iconName: String {
        switch self {
        case .standard: return "scope"
        case .smooth:   return "waveform.path"
        case .vehicle:  return "car.fill"
        case .zeroDoF:  return "lock.fill"
        }
    }
}

enum IMUTargetFrequency: Int, CaseIterable, Identifiable {
    case hz500 = 500
    case hz200 = 200
    case hz100 = 100

    var id: Int { rawValue }
    var hz: Float { Float(rawValue) }
    var title: String { "\(rawValue) Hz" }
}

enum RefreshRatePreference: Int, CaseIterable, Identifiable {
    case auto = 0
    case hz120 = 120
    case hz90 = 90
    case hz60 = 60

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .auto:  return "自動 (眼鏡原生)"
        case .hz120: return "120 Hz"
        case .hz90:  return "90 Hz"
        case .hz60:  return "60 Hz"
        }
    }
}

enum SpatialAudioMode: Int, CaseIterable, Identifiable {
    case zeroDoF = 0
    case threeDoF = 1

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .zeroDoF:  return "0 DoF 開放式聲場"
        case .threeDoF: return "3 DoF 頭部追蹤聲場"
        }
    }
}

// MARK: - Telemetry Snapshots
struct IMUTelemetrySnapshot: Sendable {
    var connected: Bool = false
    var sourceLabel: String = "等待 StarV View USB"
    var transportLabel: String = "未連接"
    var deviceLabel: String = "—"
    var activeEndpoint: UInt8 = 0
    var targetHz: Int = 500
    var measuredHz: Double = 0
    var packetCount: UInt64 = 0
    var droppedPackets: UInt64 = 0
    var calibrated: Bool = false
    var calibProgress: Float = 0
    var gyroBias: SIMD3<Float> = .zero
    var eulerDeg: SIMD3<Float> = .zero // (yaw, pitch, roll)
    var quaternion: SIMD4<Float> = SIMD4<Float>(1, 0, 0, 0) // (w, x, y, z)
    var predictionLeadMs: Float = 8.0
    var udpFallbackActive: Bool = false
}

struct RenderTelemetrySnapshot: Sendable {
    var measuredFPS: Double = 0
    var targetRefreshHz: Double = 120
    var drawableWidth: Int = 0
    var drawableHeight: Int = 0
    var activeStreams: Int = 0
    var hdrEnabled: Bool = false
    var minLum: Float = 0
    var stdLum: Float = 0.22
    var contrastStrength: Float = 1.15
    var blackFloor: Float = 0
}

// MARK: - Persistent User Preferences
final class StarVPreferences {
    static let shared = StarVPreferences()
    private let d = UserDefaults.standard

    private enum Keys {
        static let displayMode = "starv.displayMode"
        static let stabMode = "starv.stabMode"
        static let smoothness = "starv.smoothness"
        static let lockRoll = "starv.lockRoll"
        static let vehicleFollow = "starv.vehicleFollow"
        static let pitchRecenter = "starv.pitchRecenter"
        static let predictionMs = "starv.predictionMs"
        static let imuFreq = "starv.imuFreq"
        static let refreshRate = "starv.refreshRate"
        static let hdrEnabled = "starv.hdrEnabled"
        static let audioMode = "starv.audioMode"
        static let screenScale = "starv.screenScale"
        static let screenDistance = "starv.screenDistance"
        static let screenCurvature = "starv.screenCurvature"
        static let roundedCorners = "starv.roundedCorners"
        static let hfovDegrees = "starv.hfovDegrees"
    }

    var displayMode: DisplayMode {
        get { DisplayMode(rawValue: d.integer(forKey: Keys.displayMode)) ?? .single16x9 }
        set { d.set(newValue.rawValue, forKey: Keys.displayMode) }
    }

    var stabilizationMode: StabilizationMode {
        get {
            guard d.object(forKey: Keys.stabMode) != nil else { return .smooth }
            return StabilizationMode(rawValue: d.integer(forKey: Keys.stabMode)) ?? .smooth
        }
        set { d.set(newValue.rawValue, forKey: Keys.stabMode) }
    }

    var smoothness: Float {
        get { d.object(forKey: Keys.smoothness) != nil ? d.float(forKey: Keys.smoothness) : 0.55 }
        set { d.set(newValue, forKey: Keys.smoothness) }
    }

    var lockHorizonRoll: Bool {
        get { d.bool(forKey: Keys.lockRoll) }
        set { d.set(newValue, forKey: Keys.lockRoll) }
    }

    var vehicleYawFollow: Bool {
        get { d.bool(forKey: Keys.vehicleFollow) }
        set { d.set(newValue, forKey: Keys.vehicleFollow) }
    }

    var pitchRecenterEnabled: Bool {
        get { d.bool(forKey: Keys.pitchRecenter) }
        set { d.set(newValue, forKey: Keys.pitchRecenter) }
    }

    var predictionLeadMs: Float {
        get { d.object(forKey: Keys.predictionMs) != nil ? d.float(forKey: Keys.predictionMs) : 8.0 }
        set { d.set(newValue, forKey: Keys.predictionMs) }
    }

    var imuFrequency: IMUTargetFrequency {
        get { IMUTargetFrequency(rawValue: d.integer(forKey: Keys.imuFreq)) ?? .hz500 }
        set { d.set(newValue.rawValue, forKey: Keys.imuFreq) }
    }

    var refreshRate: RefreshRatePreference {
        get { RefreshRatePreference(rawValue: d.integer(forKey: Keys.refreshRate)) ?? .auto }
        set { d.set(newValue.rawValue, forKey: Keys.refreshRate) }
    }

    var hdrEnabled: Bool {
        get { d.object(forKey: Keys.hdrEnabled) != nil ? d.bool(forKey: Keys.hdrEnabled) : false }
        set { d.set(newValue, forKey: Keys.hdrEnabled) }
    }

    var audioMode: SpatialAudioMode {
        get { SpatialAudioMode(rawValue: d.integer(forKey: Keys.audioMode)) ?? .zeroDoF }
        set { d.set(newValue.rawValue, forKey: Keys.audioMode) }
    }

    var screenScale: Float {
        get { d.object(forKey: Keys.screenScale) != nil ? d.float(forKey: Keys.screenScale) : 1.0 }
        set { d.set(newValue, forKey: Keys.screenScale) }
    }

    var screenDistance: Float {
        get { d.object(forKey: Keys.screenDistance) != nil ? d.float(forKey: Keys.screenDistance) : ViewConfig.defaultQuadDistance }
        set { d.set(newValue, forKey: Keys.screenDistance) }
    }

    var screenCurvature: Float {
        get { d.object(forKey: Keys.screenCurvature) != nil ? d.float(forKey: Keys.screenCurvature) : 0.25 }
        set { d.set(newValue, forKey: Keys.screenCurvature) }
    }

    var roundedCorners: Bool {
        get { d.object(forKey: Keys.roundedCorners) != nil ? d.bool(forKey: Keys.roundedCorners) : true }
        set { d.set(newValue, forKey: Keys.roundedCorners) }
    }

    var hfovDegrees: Float {
        get { d.object(forKey: Keys.hfovDegrees) != nil ? d.float(forKey: Keys.hfovDegrees) : ViewConfig.nativeHFOVDegrees }
        set { d.set(newValue, forKey: Keys.hfovDegrees) }
    }
}
