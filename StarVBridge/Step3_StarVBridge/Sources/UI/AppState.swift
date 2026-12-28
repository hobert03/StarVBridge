import Foundation
import CoreGraphics
import Observation

struct ScreenOption: Identifiable, Hashable {
    let id: CGDirectDisplayID
    let title: String
}

@MainActor
@Observable
final class StarVAppState {
    // Display & StarV View Optics
    var displayMode: DisplayMode = .single16x9
    var refreshRatePref: RefreshRatePreference = .auto
    var activeRefreshHz: Double = 120.0
    var screenScale: Float = 1.0
    var screenDistance: Float = ViewConfig.defaultQuadDistance
    var screenCurvature: Float = 0.25
    var roundedCorners: Bool = true
    var hfovDegrees: Float = ViewConfig.nativeHFOVDegrees

    // 3 DoF & IMU
    var stabMode: StabilizationMode = .smooth
    var smoothness: Float = 0.55
    var lockHorizonRoll: Bool = false
    var vehicleYawFollow: Bool = false
    var pitchRecenterEnabled: Bool = false
    var predictionLeadMs: Float = 8.0
    var imuFrequency: IMUTargetFrequency = .hz500

    // HDR & Spatial Audio
    var hdrEnabled: Bool = false
    var audioEnabled: Bool = false
    var audioMode: SpatialAudioMode = .zeroDoF
    var audioStatus: String = "未啟用 · Ctrl+Opt+A 開關"

    // Connection & Display Status
    var screenPermGranted: Bool = false
    var targetScreenName: String = "偵測中..."
    var targetScreenSize: CGSize = .zero
    var isExternalLocked: Bool = false
    var selectedDisplayID: CGDirectDisplayID = 0 // 0 = Auto
    var availableScreens: [ScreenOption] = []

    // Live Telemetry & Debug
    var imuTelemetry = IMUTelemetrySnapshot()
    var renderTelemetry = RenderTelemetrySnapshot()
    var logs: [DiagLogEntry] = []

    // Action Hooks (wired by AppDelegate)
    var onSelectDisplayMode: ((DisplayMode) -> Void)?
    var onSelectRefreshRate: ((RefreshRatePreference) -> Void)?
    var onSelectTargetDisplay: ((CGDirectDisplayID?) -> Void)?
    var onRelockDisplay: (() -> Void)?
    var onRequestScreenPerm: (() -> Void)?

    var onSelectStabMode: ((StabilizationMode) -> Void)?
    var onSmoothnessChanged: ((Float) -> Void)?
    var onLockRollChanged: ((Bool) -> Void)?
    var onVehicleFollowChanged: ((Bool) -> Void)?
    var onPitchRecenterChanged: ((Bool) -> Void)?
    var onPredictionLeadChanged: ((Float) -> Void)?
    var onSelectIMUFrequency: ((IMUTargetFrequency) -> Void)?
    var onRecalibrateIMU: (() -> Void)?
    var onRescanUSB: (() -> Void)?

    var onScaleChanged: ((Float) -> Void)?
    var onDistanceChanged: ((Float) -> Void)?
    var onCurvatureChanged: ((Float) -> Void)?
    var onRoundedCornersChanged: ((Bool) -> Void)?
    var onHFOVChanged: ((Float) -> Void)?
    var onResetOpticsDefaults: (() -> Void)?

    var onHDRChanged: ((Bool) -> Void)?
    var onAudioEnabledChanged: ((Bool) -> Void)?
    var onAudioModeChanged: ((SpatialAudioMode) -> Void)?

    var onRecenter: (() -> Void)?
    var onQuit: (() -> Void)?
}
