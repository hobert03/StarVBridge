import SwiftUI
import AppKit

enum ControlTab: String, CaseIterable, Identifiable {
    case space = "空間顯示"
    case tracking = "3DoF 聲學"
    case debug = "Debug 診斷"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .space:    return "display.2"
        case .tracking: return "gyroscope"
        case .debug:    return "waveform.badge.magnifyingglass"
        }
    }
}

struct ControlPanelView: View {
    @Bindable var state: StarVAppState
    @State private var selectedTab: ControlTab = .space
    @State private var copiedFeedback = false

    var body: some View {
        ZStack {
            SpatialGlassBackdrop()

            VStack(spacing: 12) {
                // Header & Tab Switcher
                headerSection

                // Tab Content
                ScrollView(.vertical, showsIndicators: true) {
                    LiquidGlassGroup(spacing: 12) {
                        VStack(spacing: 12) {
                            switch selectedTab {
                            case .space:
                                heroStatusCard
                                displayModeCard
                                starVOpticsCard
                            case .tracking:
                                stabilizationCard
                                imuRateAndCalibrationCard
                                hdrAndAudioCard
                            case .debug:
                                debugImuCard
                                debugRenderCard
                                debugLogsCard
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                    }
                }

                // Bottom Pinned Liquid Glass Action Bar
                bottomActionBar
            }
            .padding(.top, 12)
            .padding(.bottom, 14)
        }
        .preferredColorScheme(.dark)
        .frame(minWidth: 440, maxWidth: 480, minHeight: 680, maxHeight: 780)
    }

    // MARK: - Header & Liquid Glass Tab Bar

    private var headerSection: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "eyeglasses")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.cyan)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("StarVBridge")
                            .font(.system(size: 15, weight: .bold))
                        Text("StarV View · 500Hz 3DoF · Swift Native")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                liveHzBadge
            }
            .padding(.horizontal, 18)

            // Liquid Glass Tab Pills
            LiquidGlassGroup(spacing: 6) {
                HStack(spacing: 6) {
                    ForEach(ControlTab.allCases) { tab in
                        let isSelected = (selectedTab == tab)
                        Button {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                selectedTab = tab
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: tab.icon)
                                    .font(.system(size: 11, weight: .semibold))
                                Text(tab.rawValue)
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .foregroundStyle(isSelected ? .white : .secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .liquidGlassCapsule(tint: isSelected ? .cyan.opacity(0.65) : nil)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private var liveHzBadge: some View {
        let imu = state.imuTelemetry
        let isZero = state.stabMode == .zeroDoF
        let color: Color = isZero ? .cyan : (imu.connected ? .green : (imu.udpFallbackActive ? .mint : .orange))
        let text: String = {
            if isZero { return "0 DoF" }
            if imu.connected {
                let hz = Int(round(imu.measuredHz))
                return hz > 0 ? "\(hz) Hz" : "\(imu.targetHz) Hz"
            }
            if imu.udpFallbackActive { return "UDP" }
            return "待機中"
        }()

        return HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
                .shadow(color: color.opacity(0.8), radius: 4)
            Text(text)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .liquidGlassCapsule(tint: color.opacity(0.28), interactive: false)
    }

    // MARK: - Tab 1: Space & Display

    private var heroStatusCard: some View {
        let imu = state.imuTelemetry
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Circle()
                    .fill(imu.connected ? Color.green : (imu.udpFallbackActive ? Color.mint : Color.orange))
                    .frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 1) {
                    Text(state.stabMode == .zeroDoF ? "追蹤模式：0 DoF 固定視角" : imu.sourceLabel)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    if imu.connected {
                        Text(String(format: "Y %+.1f° · P %+.1f° · R %+.1f° · %@ · %@",
                                    imu.eulerDeg.x, imu.eulerDeg.y, imu.eulerDeg.z,
                                    imu.transportLabel,
                                    imu.calibrated ? "已校準" : String(format: "校準中 %.0f%%", imu.calibProgress * 100)))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("免 Python 原生 IOKit USB 驅動 · 支援熱插拔 500Hz")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button {
                    state.onRescanUSB?()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                }
                .liquidGlassButton()
                .controlSize(.small)
                .help("重新掃描 StarV View USB IMU")
            }

            Divider().opacity(0.25)

            // Output Glasses Display Row
            HStack(spacing: 8) {
                Image(systemName: state.isExternalLocked ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(state.isExternalLocked ? .green : .orange)
                    .font(.system(size: 12))
                Text(state.isExternalLocked
                     ? "已鎖定「\(state.targetScreenName)」(\(Int(state.targetScreenSize.width))×\(Int(state.targetScreenSize.height)) @ \(Int(round(state.activeRefreshHz)))Hz)"
                     : "未偵測到眼鏡（目前為視窗預覽）")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(state.isExternalLocked ? .green : .orange)
                    .lineLimit(1)
                Spacer()
            }

            HStack(spacing: 8) {
                Picker("輸出螢幕", selection: Binding(
                    get: { state.selectedDisplayID },
                    set: { newVal in
                        state.selectedDisplayID = newVal
                        state.onSelectTargetDisplay?(newVal == 0 ? nil : newVal)
                    }
                )) {
                    Text("自動鎖定 StarV View").tag(CGDirectDisplayID(0))
                    ForEach(state.availableScreens) { scr in
                        Text(scr.title).tag(scr.id)
                    }
                }
                .labelsHidden()
                .controlSize(.small)

                Button("重鎖眼鏡") {
                    state.onRelockDisplay?()
                }
                .liquidGlassButton()
                .controlSize(.small)
            }

            if !state.screenPermGranted {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(.orange)
                    Text("尚未授權「螢幕錄製」權限，無法擷取虛擬桌面")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("前往授權") {
                        state.onRequestScreenPerm?()
                    }
                    .liquidGlassButton(prominent: true)
                    .controlSize(.small)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.12)))
            }
        }
        .padding(14)
        .liquidGlassCard()
    }

    private var displayModeCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("虛擬螢幕模式", systemImage: "rectangle.split.3x1")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Ctrl+Opt+1/2/3")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }

            HStack(spacing: 6) {
                ForEach(DisplayMode.allCases) { mode in
                    let sel = (state.displayMode == mode)
                    Button {
                        state.displayMode = mode
                        state.onSelectDisplayMode?(mode)
                    } label: {
                        Text(mode.shortTitle)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(sel ? .white : .secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .liquidGlassCapsule(tint: sel ? .blue.opacity(0.70) : nil)
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack {
                Text("刷新率 (StarV View 支援 120Hz)")
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Picker("刷新率", selection: Binding(
                    get: { state.refreshRatePref },
                    set: { val in
                        state.refreshRatePref = val
                        state.onSelectRefreshRate?(val)
                    }
                )) {
                    ForEach(RefreshRatePreference.allCases) { opt in
                        Text(opt.title).tag(opt)
                    }
                }
                .labelsHidden()
                .frame(width: 145)
                .controlSize(.small)
            }
        }
        .padding(14)
        .liquidGlassCard()
    }

    private var starVOpticsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("StarV View 客製化影院與光學", systemImage: "sparkles.tv")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("恢復預設") {
                    state.onResetOpticsDefaults?()
                }
                .liquidGlassButton()
                .controlSize(.mini)
            }

            GlassSliderRow(
                title: "畫面縮放 (Screen Scale)",
                valueText: String(format: "%.2fx", state.screenScale),
                value: Binding(
                    get: { state.screenScale },
                    set: { state.screenScale = $0; state.onScaleChanged?($0) }
                ),
                range: 0.6...1.8
            )

            GlassSliderRow(
                title: "虛擬觀看距離 (Distance)",
                valueText: String(format: "%.2f m", state.screenDistance),
                value: Binding(
                    get: { state.screenDistance },
                    set: { state.screenDistance = $0; state.onDistanceChanged?($0) }
                ),
                range: 1.5...5.0
            )

            GlassSliderRow(
                title: "曲面影院弧度 (Curvature)",
                valueText: "\(Int(round(state.screenCurvature * 100)))%",
                value: Binding(
                    get: { state.screenCurvature },
                    set: { state.screenCurvature = $0; state.onCurvatureChanged?($0) }
                ),
                range: 0.0...1.0
            )

            GlassSliderRow(
                title: "光學視場微調 (HFOV · 原生 43.5°)",
                valueText: String(format: "%.1f°", state.hfovDegrees),
                value: Binding(
                    get: { state.hfovDegrees },
                    set: { state.hfovDegrees = $0; state.onHFOVChanged?($0) }
                ),
                range: 38.0...50.0
            )

            Toggle(isOn: Binding(
                get: { state.roundedCorners },
                set: { state.roundedCorners = $0; state.onRoundedCornersChanged?($0) }
            )) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("圓角電影院窗口 (RayNeo SDF Rounded)")
                        .font(.system(size: 12, weight: .medium))
                    Text("柔和 OLED 邊緣抗鋸齒，適合純黑空間沉浸觀看")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)
        }
        .padding(14)
        .liquidGlassCard()
    }

    // MARK: - Tab 2: 3DoF & Acoustics

    private var stabilizationCard: some View {
        let is3DoF = (state.stabMode != .zeroDoF)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("3 DoF 追蹤與防暈車浪 (RayNeo 演算法)", systemImage: "gyroscope")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Ctrl+Opt+M 切換")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                ForEach(StabilizationMode.allCases) { mode in
                    let sel = (state.stabMode == mode)
                    Button {
                        state.stabMode = mode
                        state.onSelectStabMode?(mode)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: mode.iconName)
                                .font(.system(size: 11))
                            Text(mode.title)
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(sel ? .white : .secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .liquidGlassCapsule(tint: sel ? .cyan.opacity(0.68) : nil)
                    }
                    .buttonStyle(.plain)
                }
            }

            GlassSliderRow(
                title: "過渡平滑度 (Hermite Smoothstep)",
                valueText: "\(Int(round(state.smoothness * 100)))%",
                value: Binding(
                    get: { state.smoothness },
                    set: { state.smoothness = $0; state.onSmoothnessChanged?($0) }
                ),
                range: 0.0...1.0,
                disabled: !is3DoF
            )

            GlassSliderRow(
                title: "500Hz 運動預測補償 (Latency Lead)",
                valueText: String(format: "%.1f ms", state.predictionLeadMs),
                value: Binding(
                    get: { state.predictionLeadMs },
                    set: { state.predictionLeadMs = $0; state.onPredictionLeadChanged?($0) }
                ),
                range: 0.0...16.0,
                disabled: !is3DoF || state.stabMode == .vehicle
            )

            Divider().opacity(0.25)

            VStack(spacing: 8) {
                Toggle("鎖定水平線 (防顛簸歪斜)", isOn: Binding(
                    get: { state.lockHorizonRoll },
                    set: { state.lockHorizonRoll = $0; state.onLockRollChanged?($0) }
                ))
                .disabled(!is3DoF)

                Toggle("行車緩慢跟隨 (轉彎自動回正)", isOn: Binding(
                    get: { state.vehicleYawFollow },
                    set: { state.vehicleYawFollow = $0; state.onVehicleFollowChanged?($0) }
                ))
                .disabled(!is3DoF)

                Toggle("俯仰置中 / 躺平模式 (置中時連同 Pitch 歸零)", isOn: Binding(
                    get: { state.pitchRecenterEnabled },
                    set: { state.pitchRecenterEnabled = $0; state.onPitchRecenterChanged?($0) }
                ))
                .disabled(!is3DoF)
            }
            .font(.system(size: 12))
            .toggleStyle(.switch)
            .controlSize(.small)
        }
        .padding(14)
        .liquidGlassCard()
    }

    private var imuRateAndCalibrationCard: some View {
        let imu = state.imuTelemetry
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("原生 500Hz USB IMU 設定", systemImage: "cpu")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(imu.calibrated ? "零偏已鎖定" : "靜置校準中")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(imu.calibrated ? .green : .orange)
            }

            HStack(spacing: 6) {
                ForEach(IMUTargetFrequency.allCases) { freq in
                    let sel = (state.imuFrequency == freq)
                    Button {
                        state.imuFrequency = freq
                        state.onSelectIMUFrequency?(freq)
                    } label: {
                        Text(freq.title)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(sel ? .white : .secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .liquidGlassCapsule(tint: sel ? .green.opacity(0.65) : nil)
                    }
                    .buttonStyle(.plain)
                }
            }

            if imu.connected && !imu.calibrated {
                ProgressView(value: Double(imu.calibProgress))
                    .progressViewStyle(.linear)
                    .tint(.cyan)
            }

            HStack(spacing: 8) {
                Button {
                    state.onRecalibrateIMU?()
                } label: {
                    Label("重新校準陀螺儀 (⌃⌥C)", systemImage: "dial.medium")
                        .font(.system(size: 11, weight: .medium))
                        .frame(maxWidth: .infinity)
                }
                .liquidGlassButton()
                .controlSize(.small)

                Button {
                    state.onRescanUSB?()
                } label: {
                    Label("重連 USB", systemImage: "cable.connector")
                        .font(.system(size: 11, weight: .medium))
                }
                .liquidGlassButton()
                .controlSize(.small)
            }
        }
        .padding(14)
        .liquidGlassCard()
    }

    private var hdrAndAudioCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            // HDR600
            Toggle(isOn: Binding(
                get: { state.hdrEnabled },
                set: { state.hdrEnabled = $0; state.onHDRChanged?($0) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("System HDR600 (700 nits Max)")
                        .font(.system(size: 12, weight: .semibold))
                    Text("自動對比 + 軟拐點高光壓縮 + TPDF FRC 抖動 · 不自動調亮度 (⌃⌥H)")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Divider().opacity(0.25)

            // StarV View AAC2408 Open-Ear Spatial Audio
            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: Binding(
                    get: { state.audioEnabled },
                    set: { state.audioEnabled = $0; state.onAudioEnabledChanged?($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("StarV View 開放式空間音訊 (AAC2408 + AW88166)")
                            .font(.system(size: 12, weight: .semibold))
                        Text(state.audioStatus)
                            .font(.system(size: 10))
                            .foregroundStyle(state.audioEnabled ? .green : .secondary)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                HStack(spacing: 6) {
                    ForEach(SpatialAudioMode.allCases) { mode in
                        let sel = (state.audioMode == mode)
                        Button {
                            state.audioMode = mode
                            state.onAudioModeChanged?(mode)
                        } label: {
                            Text(mode.title)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(sel ? .white : .secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .liquidGlassCapsule(tint: sel ? .indigo.opacity(0.65) : nil)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(14)
        .liquidGlassCard()
    }

    // MARK: - Tab 3: Live Debug & Telemetry

    private var debugImuCard: some View {
        let imu = state.imuTelemetry
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("IMU 500Hz 即時遙測", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(imu.deviceLabel)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                TelemetryTile(
                    label: "實測頻率",
                    value: String(format: "%.1f / %d Hz", imu.measuredHz, imu.targetHz),
                    accent: imu.measuredHz >= 450 ? .green : (imu.measuredHz > 0 ? .cyan : .secondary)
                )
                TelemetryTile(
                    label: "傳輸層",
                    value: imu.transportLabel,
                    accent: imu.connected ? .green : .orange
                )
                TelemetryTile(
                    label: "活躍端點",
                    value: imu.activeEndpoint > 0 ? String(format: "0x%02X", imu.activeEndpoint) : "—",
                    accent: .cyan
                )
                TelemetryTile(
                    label: "總封包數",
                    value: "\(imu.packetCount)"
                )
                TelemetryTile(
                    label: "遺失封包",
                    value: "\(imu.droppedPackets)",
                    accent: imu.droppedPackets == 0 ? .green : .orange
                )
                TelemetryTile(
                    label: "預測補償",
                    value: String(format: "%.1f ms", state.predictionLeadMs)
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(String(format: "Euler : Yaw %+7.2f°  Pitch %+7.2f°  Roll %+7.2f°",
                            imu.eulerDeg.x, imu.eulerDeg.y, imu.eulerDeg.z))
                Text(String(format: "Quat  : w=%+.4f  x=%+.4f  y=%+.4f  z=%+.4f",
                            imu.quaternion.x, imu.quaternion.y, imu.quaternion.z, imu.quaternion.w))
                Text(String(format: "Bias  : (%+.5f, %+.5f, %+.5f) rad/s [%@]",
                            imu.gyroBias.x, imu.gyroBias.y, imu.gyroBias.z,
                            imu.calibrated ? "LOCKED" : "CALIBRATING"))
            }
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.28)))
        }
        .padding(14)
        .liquidGlassCard()
    }

    private var debugRenderCard: some View {
        let r = state.renderTelemetry
        return VStack(alignment: .leading, spacing: 10) {
            Label("Metal 渲染與 HDR600 遙測", systemImage: "cpu.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                TelemetryTile(
                    label: "渲染幀率",
                    value: String(format: "%.1f / %.0f fps", r.measuredFPS, r.targetRefreshHz),
                    accent: r.measuredFPS >= (r.targetRefreshHz * 0.9) ? .green : .cyan
                )
                TelemetryTile(
                    label: "繪製解析度",
                    value: "\(r.drawableWidth)×\(r.drawableHeight)"
                )
                TelemetryTile(
                    label: "擷取串流",
                    value: "\(r.activeStreams) active"
                )
                TelemetryTile(
                    label: "HDR 對比係數",
                    value: r.hdrEnabled ? String(format: "%.3f", r.contrastStrength) : "SDR"
                )
                TelemetryTile(
                    label: "HDR 黑階基底",
                    value: r.hdrEnabled ? String(format: "%.4f", r.blackFloor) : "—"
                )
                TelemetryTile(
                    label: "亮度標準差",
                    value: r.hdrEnabled ? String(format: "%.3f", r.stdLum) : "—"
                )
            }
        }
        .padding(14)
        .liquidGlassCard()
    }

    private var debugLogsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("即時診斷日誌", systemImage: "terminal")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(copiedFeedback ? "已複製" : "複製日誌") {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(DiagnosticsLog.shared.exportText(), forType: .string)
                    copiedFeedback = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        copiedFeedback = false
                    }
                }
                .liquidGlassButton()
                .controlSize(.mini)

                Button("清除") {
                    DiagnosticsLog.shared.clear()
                    state.logs = []
                }
                .liquidGlassButton()
                .controlSize(.mini)
            }

            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(state.logs.reversed()) { entry in
                        HStack(alignment: .top, spacing: 5) {
                            Text(entry.timestamp)
                                .foregroundStyle(.tertiary)
                            Text("[\(entry.category)]")
                                .foregroundStyle(.cyan.opacity(0.85))
                            Text(entry.message)
                                .foregroundStyle(logColor(entry.level))
                                .textSelection(.enabled)
                        }
                        .font(.system(size: 10, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(8)
            }
            .frame(height: 155)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.35)))
        }
        .padding(14)
        .liquidGlassCard()
    }

    private func logColor(_ level: DiagLogEntry.Level) -> Color {
        switch level {
        case .info:  return .primary.opacity(0.9)
        case .warn:  return .orange
        case .error: return .red
        }
    }

    // MARK: - Bottom Action Bar

    private var bottomActionBar: some View {
        LiquidGlassGroup(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    state.onRecenter?()
                } label: {
                    Label("置中畫面 (⌃⌥R)", systemImage: "scope")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .liquidGlassButton(prominent: true)
                .keyboardShortcut("\r", modifiers: [])

                Button {
                    state.onQuit?()
                } label: {
                    Text("退出")
                        .font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 4)
                }
                .liquidGlassButton()
            }
            .padding(.horizontal, 16)
        }
    }
}
