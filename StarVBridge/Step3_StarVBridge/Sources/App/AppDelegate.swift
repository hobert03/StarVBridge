import Cocoa
import Metal
import MetalKit
import CoreGraphics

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

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let prefs = StarVPreferences.shared
    private let state = StarVAppState()
    private let headTracker = HeadTracker3DoF(udpPort: IMUMapping.udpPort)

    private var nativeIMU: StarVNativeIMU!
    private var audioEngine: StarVSpatialAudioEngine!
    private var hotKeyManager: HotKeyManager!

    private var glassesWindow: KeyableWindow!
    private var mtkView: MTKView!
    private var renderer: MetalSpaceRenderer!
    private var controlPanel: ControlPanelWindowController?

    private var virtualDisplays: [CGVirtualDisplay] = []
    private var modeSwitchWorkItem: DispatchWorkItem?
    private var statusTimer: Timer?

    private var statusItem: NSStatusItem?
    private var modeMenuItems: [DisplayMode: NSMenuItem] = [:]
    private var hdrMenuItem: NSMenuItem?
    private var zeroDoFMenuItem: NSMenuItem?
    private var audioMenuItem: NSMenuItem?
    private var permissionMenuItem: NSMenuItem?

    private var currentMode: DisplayMode = .single16x9
    private var lastThreeDoFMode: StabilizationMode = .smooth
    private var selectedTargetDisplayID: CGDirectDisplayID?
    private var currentLockedScreenName: String = ""
    private var currentLockedScreenSize: CGSize = .zero
    private var currentIsExternalLocked: Bool = false
    private var activeRefreshHz: Double = 120.0

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        DiagnosticsLog.shared.log("App", "StarVBridge 2.0 starting (Swift Native 500Hz IMU + macOS Liquid Glass)")

        // 1. Restore saved StarV View preferences
        currentMode = prefs.displayMode
        let savedStab = prefs.stabilizationMode
        if savedStab != .zeroDoF { lastThreeDoFMode = savedStab }

        headTracker.stabilizationMode = savedStab
        headTracker.smoothness = prefs.smoothness
        headTracker.lockHorizonRoll = prefs.lockHorizonRoll
        headTracker.vehicleYawFollow = prefs.vehicleYawFollow
        headTracker.pitchRecenterEnabled = prefs.pitchRecenterEnabled
        headTracker.predictionLeadMs = prefs.predictionLeadMs

        // 2. Initialize Native Swift 500Hz USB IMU -> direct zero-hop feed to HeadTracker3DoF
        let trackerRef = headTracker
        nativeIMU = StarVNativeIMU(
            initialFrequency: prefs.imuFrequency,
            onSample: { quat, calGyro, _ in
                trackerRef.onNativeIMU(quaternion: quat, calibratedGyro: calGyro)
            }
        )

        // 3. Initialize StarV View Spatial Audio Engine
        audioEngine = StarVSpatialAudioEngine(headTracker: headTracker)
        audioEngine.audioMode = prefs.audioMode
        audioEngine.onStateChanged = { [weak self] in
            self?.syncAllUI()
        }

        // 4. Locate physical StarV View glasses screen & configure Metal window
        DisplayHelper.ensureExternalDisplaysUnmirrored(excludingVirtualIDs: [])
        let (targetScreen, isExternal) = DisplayHelper.findExternalGlassesScreen(excludingVirtualIDs: [])
        activeRefreshHz = DisplayHelper.resolveRefreshRate(preference: prefs.refreshRate, glassesScreen: targetScreen)
        DiagnosticsLog.shared.log(
            "Display",
            "Target glasses screen: \"\(targetScreen.localizedName)\" external=\(isExternal) nativeHz=\(Int(round(DisplayHelper.physicalRefreshRate(of: targetScreen)))) activeHz=\(Int(round(activeRefreshHz)))"
        )

        let rect = isExternal
            ? NSRect(origin: .zero, size: targetScreen.frame.size)
            : NSRect(x: 80, y: 120, width: 800, height: 450)
        let style: NSWindow.StyleMask = isExternal
            ? [.borderless]
            : [.titled, .closable, .resizable]

        glassesWindow = KeyableWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false, screen: targetScreen)
        glassesWindow.allowUnconstrainedFrame = isExternal
        glassesWindow.backgroundColor = .black

        guard let mtlDev = MTLCreateSystemDefaultDevice() else {
            DiagnosticsLog.shared.log("Metal", "Metal device unavailable", level: .error)
            NSApp.terminate(nil)
            return
        }

        mtkView = MTKView(frame: glassesWindow.contentView!.bounds, device: mtlDev)
        mtkView.autoresizingMask = [.width, .height]
        mtkView.clearColor = MTLClearColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
        mtkView.preferredFramesPerSecond = Int(round(activeRefreshHz))

        guard let spaceRenderer = MetalSpaceRenderer(mtkView: mtkView, headTracker: headTracker) else {
            NSApp.terminate(nil)
            return
        }
        renderer = spaceRenderer
        renderer.targetScale = prefs.screenScale
        renderer.targetDistance = prefs.screenDistance
        renderer.targetCurvature = prefs.screenCurvature
        renderer.roundedCorners = prefs.roundedCorners
        renderer.hfovDegrees = prefs.hfovDegrees
        renderer.hdrEnabled = prefs.hdrEnabled
        renderer.targetRefreshHz = activeRefreshHz

        mtkView.delegate = renderer
        glassesWindow.contentView = mtkView
        applyGlassesWindowFrame()

        glassesWindow.onKeyDown = { [weak self] event in
            self?.handlePreviewKeyDown(event)
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.updateGlassesWindowPlacement()
                self.syncAllUI()
            }
        }

        // 5. Wire Liquid Glass Control Panel & Menu Bar
        wireStateActions()
        syncAllUI()

        let hostScreen = DisplayHelper.findHostControlScreen(
            excludingVirtualIDs: [],
            glassesScreen: targetScreen,
            isGlassesExternal: isExternal
        )
        let panel = ControlPanelWindowController(state: state, hostScreen: hostScreen)
        self.controlPanel = panel
        panel.showWindow(nil)
        panel.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        buildMenuBar()

        // 6. Global Hotkeys + Start 500Hz Native USB IMU + Optional UDP Fallback
        hotKeyManager = HotKeyManager { [weak self] action in
            Task { @MainActor [weak self] in
                self?.handleHotKey(action)
            }
        }
        hotKeyManager.registerAll()

        nativeIMU.start()
        headTracker.startUDPFallback()

        requestScreenRecordingPermission(promptUser: true)
        switchDisplayMode(currentMode)

        // Live telemetry UI refresh (6 Hz for snappy Euler / Hz / FPS gauges without CPU overhead)
        statusTimer = Timer.scheduledTimer(withTimeInterval: 0.16, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncAllUI()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showControlPanel()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        DiagnosticsLog.shared.log("App", "Shutting down StarVBridge...")
        statusTimer?.invalidate()
        modeSwitchWorkItem?.cancel()
        hotKeyManager?.unregisterAll()
        nativeIMU?.stop()
        headTracker.stopUDPFallback()
        audioEngine?.stopBlockingForExit()
        renderer?.stopAll()
        virtualDisplays.removeAll()
    }

    // MARK: - SwiftUI State Action Wiring

    private func wireStateActions() {
        state.onSelectDisplayMode = { [weak self] mode in self?.switchDisplayMode(mode) }
        state.onSelectRefreshRate = { [weak self] pref in self?.setRefreshRatePreference(pref) }
        state.onSelectTargetDisplay = { [weak self] did in self?.selectTargetDisplay(did) }
        state.onRelockDisplay = { [weak self] in self?.updateGlassesWindowPlacement(); self?.syncAllUI() }
        state.onRequestScreenPerm = { [weak self] in self?.requestScreenRecordingPermission(promptUser: true) }

        state.onSelectStabMode = { [weak self] mode in self?.applyStabilizationMode(mode) }
        state.onSmoothnessChanged = { [weak self] v in
            guard let self = self else { return }
            self.headTracker.smoothness = v
            self.prefs.smoothness = v
        }
        state.onLockRollChanged = { [weak self] on in
            guard let self = self else { return }
            self.headTracker.lockHorizonRoll = on
            self.prefs.lockHorizonRoll = on
        }
        state.onVehicleFollowChanged = { [weak self] on in
            guard let self = self else { return }
            self.headTracker.vehicleYawFollow = on
            self.prefs.vehicleYawFollow = on
        }
        state.onPitchRecenterChanged = { [weak self] on in
            guard let self = self else { return }
            self.headTracker.pitchRecenterEnabled = on
            self.prefs.pitchRecenterEnabled = on
        }
        state.onPredictionLeadChanged = { [weak self] ms in
            guard let self = self else { return }
            self.headTracker.predictionLeadMs = ms
            self.prefs.predictionLeadMs = ms
        }
        state.onSelectIMUFrequency = { [weak self] freq in
            guard let self = self else { return }
            self.prefs.imuFrequency = freq
            self.nativeIMU.setTargetFrequency(freq)
        }
        state.onRecalibrateIMU = { [weak self] in self?.nativeIMU.requestRecalibration() }
        state.onRescanUSB = { [weak self] in self?.nativeIMU.rescan() }

        state.onScaleChanged = { [weak self] s in
            guard let self = self else { return }
            self.renderer.targetScale = s
            self.prefs.screenScale = s
        }
        state.onDistanceChanged = { [weak self] d in
            guard let self = self else { return }
            self.renderer.targetDistance = d
            self.prefs.screenDistance = d
        }
        state.onCurvatureChanged = { [weak self] c in
            guard let self = self else { return }
            self.renderer.targetCurvature = c
            self.prefs.screenCurvature = c
        }
        state.onRoundedCornersChanged = { [weak self] on in
            guard let self = self else { return }
            self.renderer.roundedCorners = on
            self.prefs.roundedCorners = on
        }
        state.onHFOVChanged = { [weak self] fov in
            guard let self = self else { return }
            self.renderer.hfovDegrees = fov
            self.prefs.hfovDegrees = fov
        }
        state.onResetOpticsDefaults = { [weak self] in self?.resetOpticsDefaults() }

        state.onHDRChanged = { [weak self] on in self?.setHDREnabled(on) }
        state.onAudioEnabledChanged = { [weak self] on in self?.setAudioEnabled(on) }
        state.onAudioModeChanged = { [weak self] mode in
            guard let self = self else { return }
            self.prefs.audioMode = mode
            self.audioEngine.audioMode = mode
        }

        state.onRecenter = { [weak self] in self?.headTracker.recenter() }
        state.onQuit = { NSApp.terminate(nil) }
    }

    // MARK: - Menu Bar

    private func buildMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "StarV"
        let menu = NSMenu()
        menu.autoenablesItems = false

        let showItem = NSMenuItem(title: "顯示 Liquid Glass 控制中心", action: #selector(onShowPanelMenu(_:)), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)
        menu.addItem(.separator())

        for mode in DisplayMode.allCases {
            let mItem = NSMenuItem(title: mode.title, action: #selector(onSelectModeMenu(_:)), keyEquivalent: "\(mode.rawValue)")
            mItem.tag = mode.rawValue
            mItem.target = self
            menu.addItem(mItem)
            modeMenuItems[mode] = mItem
        }

        menu.addItem(.separator())

        let hItem = NSMenuItem(title: "System HDR600 (700nits Max + FRC)", action: #selector(onToggleHDRMenu(_:)), keyEquivalent: "h")
        hItem.target = self
        hItem.state = renderer.hdrEnabled ? .on : .off
        menu.addItem(hItem)
        hdrMenuItem = hItem

        let zeroItem = NSMenuItem(title: "0 DoF 固定模式", action: #selector(onToggleZeroDoFMenu(_:)), keyEquivalent: "0")
        zeroItem.target = self
        zeroItem.state = (headTracker.stabilizationMode == .zeroDoF) ? .on : .off
        menu.addItem(zeroItem)
        zeroDoFMenuItem = zeroItem

        let aItem = NSMenuItem(title: "StarV View 開放式空間音訊 (AAC2408)", action: #selector(onToggleAudioMenu(_:)), keyEquivalent: "a")
        aItem.target = self
        aItem.state = audioEngine.isEnabled ? .on : .off
        menu.addItem(aItem)
        audioMenuItem = aItem

        let recItem = NSMenuItem(title: "置中畫面 (Ctrl+Opt+R)", action: #selector(onRecenterMenu(_:)), keyEquivalent: "r")
        recItem.target = self
        menu.addItem(recItem)

        let calItem = NSMenuItem(title: "重新校準陀螺儀零偏 (Ctrl+Opt+C)", action: #selector(onRecalibrateMenu(_:)), keyEquivalent: "")
        calItem.target = self
        menu.addItem(calItem)

        let permTitle = CGPreflightScreenCaptureAccess() ? "螢幕錄製權限：已授權" : "授與螢幕錄製權限..."
        let pItem = NSMenuItem(title: permTitle, action: #selector(onPermMenu(_:)), keyEquivalent: "")
        pItem.target = self
        menu.addItem(pItem)
        permissionMenuItem = pItem

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 StarVBridge", action: #selector(onQuitMenu(_:)), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        statusItem = item
    }

    @objc private func onShowPanelMenu(_ sender: Any?) { showControlPanel() }
    @objc private func onSelectModeMenu(_ sender: NSMenuItem) {
        if let mode = DisplayMode(rawValue: sender.tag) { switchDisplayMode(mode) }
    }
    @objc private func onToggleHDRMenu(_ sender: Any?) { setHDREnabled(!renderer.hdrEnabled) }
    @objc private func onToggleZeroDoFMenu(_ sender: Any?) {
        if headTracker.stabilizationMode == .zeroDoF {
            applyStabilizationMode(lastThreeDoFMode)
        } else {
            applyStabilizationMode(.zeroDoF)
        }
    }
    @objc private func onToggleAudioMenu(_ sender: Any?) { setAudioEnabled(!audioEngine.isEnabled) }
    @objc private func onRecenterMenu(_ sender: Any?) { headTracker.recenter() }
    @objc private func onRecalibrateMenu(_ sender: Any?) { nativeIMU.requestRecalibration() }
    @objc private func onPermMenu(_ sender: Any?) { requestScreenRecordingPermission(promptUser: true) }
    @objc private func onQuitMenu(_ sender: Any?) { NSApp.terminate(nil) }

    private func showControlPanel() {
        controlPanel?.showWindow(nil)
        controlPanel?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Actions & HotKeys

    private func handleHotKey(_ action: HotKeyAction) {
        switch action {
        case .recenter:       headTracker.recenter()
        case .mode16x9:       switchDisplayMode(.single16x9)
        case .mode21x9:       switchDisplayMode(.single21x9)
        case .modeTriple:     switchDisplayMode(.triple16x9)
        case .toggleHDR:      setHDREnabled(!renderer.hdrEnabled)
        case .toggleAudio:    setAudioEnabled(!audioEngine.isEnabled)
        case .recalibrateIMU: nativeIMU.requestRecalibration()
        case .cycleStab:
            let all = StabilizationMode.allCases
            let idx = all.firstIndex(of: headTracker.stabilizationMode) ?? 0
            applyStabilizationMode(all[(idx + 1) % all.count])
        }
    }

    private func handlePreviewKeyDown(_ event: NSEvent) {
        switch event.charactersIgnoringModifiers?.lowercased() {
        case " ", "r": headTracker.recenter()
        case "1": switchDisplayMode(.single16x9)
        case "2": switchDisplayMode(.single21x9)
        case "3": switchDisplayMode(.triple16x9)
        case "h": setHDREnabled(!renderer.hdrEnabled)
        case "a": setAudioEnabled(!audioEngine.isEnabled)
        case "c": nativeIMU.requestRecalibration()
        case "=", "+":
            let s = min(1.8, renderer.targetScale + 0.1)
            renderer.targetScale = s; prefs.screenScale = s; syncAllUI()
        case "-", "_":
            let s = max(0.6, renderer.targetScale - 0.1)
            renderer.targetScale = s; prefs.screenScale = s; syncAllUI()
        case "q", "\u{1b}":
            NSApp.terminate(nil)
        default:
            break
        }
    }

    private func applyStabilizationMode(_ mode: StabilizationMode) {
        if mode != .zeroDoF { lastThreeDoFMode = mode }
        headTracker.applyPreset(mode)
        prefs.stabilizationMode = mode
        prefs.smoothness = headTracker.smoothness
        prefs.lockHorizonRoll = headTracker.lockHorizonRoll
        prefs.vehicleYawFollow = headTracker.vehicleYawFollow
        zeroDoFMenuItem?.state = (mode == .zeroDoF) ? .on : .off
        DiagnosticsLog.shared.log("3DoF", "Stabilization mode -> \(mode.title)")
        syncAllUI()
    }

    private func setHDREnabled(_ enabled: Bool) {
        let changed = (renderer.hdrEnabled != enabled)
        renderer.hdrEnabled = enabled
        prefs.hdrEnabled = enabled
        hdrMenuItem?.state = enabled ? .on : .off
        DiagnosticsLog.shared.log("HDR", "System HDR600 (700nits Max + FRC): \(enabled ? "ON" : "OFF")")
        if changed && !virtualDisplays.isEmpty {
            switchDisplayMode(currentMode)
        } else {
            syncAllUI()
        }
    }

    private func setAudioEnabled(_ enabled: Bool) {
        audioEngine.setEnabled(enabled)
        audioMenuItem?.state = enabled ? .on : .off
        syncAllUI()
    }

    private func setRefreshRatePreference(_ pref: RefreshRatePreference) {
        prefs.refreshRate = pref
        let vIDs = Set(virtualDisplays.map { $0.displayID })
        let (scr, _) = DisplayHelper.findExternalGlassesScreen(excludingVirtualIDs: vIDs, preferredDisplayID: selectedTargetDisplayID)
        let newHz = DisplayHelper.resolveRefreshRate(preference: pref, glassesScreen: scr)
        let changed = abs(newHz - activeRefreshHz) > 0.5
        activeRefreshHz = newHz
        mtkView.preferredFramesPerSecond = Int(round(activeRefreshHz))
        renderer.targetRefreshHz = activeRefreshHz
        DiagnosticsLog.shared.log("Display", "Refresh rate preference -> \(pref.title) (active \(Int(round(activeRefreshHz)))Hz)")
        if changed && !virtualDisplays.isEmpty {
            switchDisplayMode(currentMode)
        } else {
            syncAllUI()
        }
    }

    private func resetOpticsDefaults() {
        renderer.targetScale = 1.0
        renderer.targetDistance = ViewConfig.defaultQuadDistance
        renderer.targetCurvature = 0.25
        renderer.roundedCorners = true
        renderer.hfovDegrees = ViewConfig.nativeHFOVDegrees
        prefs.screenScale = 1.0
        prefs.screenDistance = ViewConfig.defaultQuadDistance
        prefs.screenCurvature = 0.25
        prefs.roundedCorners = true
        prefs.hfovDegrees = ViewConfig.nativeHFOVDegrees
        DiagnosticsLog.shared.log("Optics", "Reset StarV View optics to native defaults (HFOV 43.5°, 2.55m, 1.0x)")
        syncAllUI()
    }

    private func selectTargetDisplay(_ displayID: CGDirectDisplayID?) {
        selectedTargetDisplayID = displayID
        updateGlassesWindowPlacement()
        syncAllUI()
    }

    // MARK: - Glasses Window Placement & Virtual Display Mode Switching

    private func updateGlassesWindowPlacement() {
        let vIDs = Set(virtualDisplays.map { $0.displayID })
        if DisplayHelper.ensureExternalDisplaysUnmirrored(excludingVirtualIDs: vIDs) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.applyGlassesWindowFrame()
            }
            return
        }
        applyGlassesWindowFrame()
    }

    private func applyGlassesWindowFrame() {
        guard glassesWindow != nil else { return }
        let vIDs = Set(virtualDisplays.map { $0.displayID })
        let (scr, isExternal) = DisplayHelper.findExternalGlassesScreen(
            excludingVirtualIDs: vIDs,
            preferredDisplayID: selectedTargetDisplayID
        )
        currentLockedScreenName = scr.localizedName
        currentLockedScreenSize = scr.frame.size
        currentIsExternalLocked = isExternal

        let resolvedHz = DisplayHelper.resolveRefreshRate(preference: prefs.refreshRate, glassesScreen: scr)
        activeRefreshHz = resolvedHz
        mtkView?.preferredFramesPerSecond = Int(round(resolvedHz))
        renderer?.targetRefreshHz = resolvedHz

        if isExternal {
            glassesWindow.allowUnconstrainedFrame = true
            if glassesWindow.styleMask != [.borderless] {
                glassesWindow.styleMask = [.borderless]
            }
            glassesWindow.level = .screenSaver
            glassesWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            glassesWindow.setFrame(scr.frame, display: true)
            glassesWindow.orderFrontRegardless()
        } else {
            glassesWindow.allowUnconstrainedFrame = false
            glassesWindow.level = .normal
            glassesWindow.collectionBehavior = []
            if glassesWindow.styleMask == [.borderless] {
                glassesWindow.styleMask = [.titled, .closable, .resizable]
                glassesWindow.setFrame(NSRect(x: 80, y: 120, width: 800, height: 450), display: true)
            }
            glassesWindow.title = "StarV 3DoF 預覽 (未偵測到眼鏡)"
        }
    }

    func switchDisplayMode(_ mode: DisplayMode) {
        // Cancel any in-flight delayed setup from rapid hotkey presses (fixes race condition)
        modeSwitchWorkItem?.cancel()

        currentMode = mode
        prefs.displayMode = mode
        for (m, item) in modeMenuItems {
            item.state = (m == mode) ? .on : .off
        }

        renderer.stopAll()
        virtualDisplays.removeAll()

        let isHDR = renderer.hdrEnabled
        let targetHz = activeRefreshHz
        let specs = mode.screenSpecs
        var created: [(displayID: CGDirectDisplayID, width: UInt32, height: UInt32, yawDeg: Float)] = []

        for (idx, spec) in specs.enumerated() {
            guard let vd = DisplayHelper.createVirtualDisplay(
                name: spec.name,
                width: spec.width,
                height: spec.height,
                refreshHz: targetHz,
                serial: UInt32(idx + 1),
                hdrEnabled: isHDR
            ) else {
                DiagnosticsLog.shared.log("Display", "Failed to create virtual display \(spec.name)", level: .error)
                continue
            }
            virtualDisplays.append(vd)
            created.append((vd.displayID, spec.width, spec.height, spec.yawDeg))
            DiagnosticsLog.shared.log(
                "Display",
                "Created virtual display [\(idx)] id=\(vd.displayID) \(spec.width)×\(spec.height)@\(Int(round(targetHz)))Hz hdr=\(isHDR) yaw=\(spec.yawDeg)°"
            )
        }

        let virtualIDs = Set(created.map { $0.displayID })
        updateGlassesWindowPlacement()

        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            DisplayHelper.arrangeVirtualDisplaysSideBySide(
                created.map { ($0.displayID, $0.width) },
                excludingVirtualIDs: virtualIDs
            )
            if isHDR {
                for item in created {
                    SkyLightHDRBridge.configureHDR(displayID: item.displayID, enabled: true)
                }
            }
            self.applyGlassesWindowFrame()
            self.renderer.configurePanels(displays: created, refreshHz: targetHz)
            self.syncAllUI()
        }
        modeSwitchWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
        syncAllUI()
    }

    private func requestScreenRecordingPermission(promptUser: Bool) {
        if CGPreflightScreenCaptureAccess() {
            permissionMenuItem?.title = "螢幕錄製權限：已授權"
            syncAllUI()
            return
        }
        permissionMenuItem?.title = "⚠ 授與螢幕錄製權限..."
        _ = CGRequestScreenCaptureAccess()
        guard promptUser else { return }

        let alert = NSAlert()
        alert.messageText = "需要「螢幕錄製」權限 (Screen Recording)"
        alert.informativeText = "請在「系統設定 → 隱私權與安全性 → 螢幕與系統音訊錄製」開啟 StarVBridge 權限，然後重新啟動程式。"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "打開系統設定")
        alert.addButton(withTitle: "稍後再試")
        if alert.runModal() == .alertFirstButtonReturn {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
        syncAllUI()
    }

    // MARK: - Sync State to SwiftUI & Menu Bar

    private func syncAllUI() {
        let vIDs = Set(virtualDisplays.map { $0.displayID })
        var avail: [ScreenOption] = []
        for scr in NSScreen.screens {
            let did = DisplayHelper.displayID(of: scr)
            if DisplayHelper.isOwnVirtualDisplay(did, screen: scr, excludingVirtualIDs: vIDs) { continue }
            let kind = (CGDisplayIsBuiltin(did) != 0) ? "內建" : "外接"
            let hz = Int(round(DisplayHelper.physicalRefreshRate(of: scr)))
            avail.append(ScreenOption(
                id: did,
                title: "\(scr.localizedName) (\(Int(scr.frame.width))×\(Int(scr.frame.height))@\(hz)Hz · \(kind))"
            ))
        }

        var imuSnap = nativeIMU.telemetrySnapshot()
        imuSnap.predictionLeadMs = headTracker.predictionLeadMs
        imuSnap.udpFallbackActive = headTracker.isReceivingUDP

        state.displayMode = currentMode
        state.refreshRatePref = prefs.refreshRate
        state.activeRefreshHz = activeRefreshHz
        state.screenScale = renderer.targetScale
        state.screenDistance = renderer.targetDistance
        state.screenCurvature = renderer.targetCurvature
        state.roundedCorners = renderer.roundedCorners
        state.hfovDegrees = renderer.hfovDegrees

        state.stabMode = headTracker.stabilizationMode
        state.smoothness = headTracker.smoothness
        state.lockHorizonRoll = headTracker.lockHorizonRoll
        state.vehicleYawFollow = headTracker.vehicleYawFollow
        state.pitchRecenterEnabled = headTracker.pitchRecenterEnabled
        state.predictionLeadMs = headTracker.predictionLeadMs
        state.imuFrequency = nativeIMU.targetFrequency

        state.hdrEnabled = renderer.hdrEnabled
        state.audioEnabled = audioEngine.isEnabled
        state.audioMode = audioEngine.audioMode
        state.audioStatus = audioEngine.statusDescription

        state.screenPermGranted = CGPreflightScreenCaptureAccess()
        state.targetScreenName = currentLockedScreenName
        state.targetScreenSize = currentLockedScreenSize
        state.isExternalLocked = currentIsExternalLocked
        state.selectedDisplayID = selectedTargetDisplayID ?? 0
        state.availableScreens = avail

        state.imuTelemetry = imuSnap
        state.renderTelemetry = renderer.telemetrySnapshot()
        state.logs = DiagnosticsLog.shared.snapshot(limit: 120)

        hdrMenuItem?.state = renderer.hdrEnabled ? .on : .off
        zeroDoFMenuItem?.state = (headTracker.stabilizationMode == .zeroDoF) ? .on : .off
        audioMenuItem?.state = audioEngine.isEnabled ? .on : .off
        permissionMenuItem?.title = state.screenPermGranted ? "螢幕錄製權限：已授權" : "⚠ 授與螢幕錄製權限..."
    }
}
