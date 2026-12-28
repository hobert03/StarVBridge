<p align="center">
  <img src="StarVBridge/Step3_StarVBridge/Assets/AppIcon.png" width="128" height="128" alt="StarVBridge App Icon" />
</p>

<h1 align="center">StarVBridge</h1>

<p align="center">
  <strong>Native Swift 500Hz 3DoF Spatial Workspace &amp; macOS 26 Liquid Glass App for StarV View AR Glasses</strong><br/>
  專為 <strong>StarV View (XGG010C)</strong> 打造的純原生 Swift 500Hz 3DoF 空間多螢幕與 Liquid Glass 應用程式（免 Python、免 libusb、單一 <code>.app</code> 封裝）
</p>

> **AI Content Notice / Gemini AI 內容標示**  
> This project and its documentation contain **Gemini AI-generated content**, including contributions from **Google Antigravity**, **Gemini Tasks**, and **Gemini Chat** (see [Credits & Development](#credits--development--開發與致謝)).  
> 本專案程式碼與文件包含 **Gemini AI** 生成及輔助開發內容，當中包括 **Google Antigravity**、**Gemini Tasks** 及 **Gemini Chat**。

---

## What's New in v3.0.0 / v3.0.0 重大更新

- **100% Native Swift + IOKit 500Hz USB/HID IMU (Zero Python / Zero libusb)**：全面以 Swift + 原生 macOS `IOKit`（`IOUSBHostDevice` 多緩衝 4-URB `ReadPipeAsync` + `IOHIDManager` 自動回退 + USB 熱插拔）取代舊版 `mac_starv_imu.py`，免裝 `libusb`/`pyusb`、免手動開終端機執行 Python，IMU 採樣率從 100Hz 提升至 **500Hz**。
- **Single Self-Contained `StarVBridge.app` + Liquid Glass App Icon**：完整封裝為單一獨立應用程式（含自訂 macOS HIG Liquid Glass App Icon，並內置 `starv-imu` 500Hz CLI 工具）。
- **macOS 26 Tahoe Liquid Glass Control Center + Live Debug Inspector**：全新 SwiftUI Liquid Glass 控制中心（macOS 14.2–15 自動優雅降級），內建三分頁（空間顯示 / 3DoF 聲學 / Debug 診斷），即時監控 500Hz 實測頻率、端點、掉包率、歐拉角、四元數、陀螺零偏、Metal FPS 與 HDR600 統計，支援一鍵複製日誌。
- **RayNeo 3DoF Enhancements + 500Hz Motion Prediction**：整合 RayNeo 實戰調優的 3DoF 演算法（Hermite Smoothstep 速度自適應 SLERP、防微震死區、在線 EMA 溫漂補償與靜置白噪死區），新增 **500Hz 預測延遲補償（0–16 ms）** 與 **俯仰置中／躺平模式（Pitch Recenter）**，並解除 0 DoF 固定模式需開啟 HDR 的限制。
- **StarV View (`XGG010C`) Deep Customization**：
  - 自動偵測眼鏡原生 **120Hz** 刷新率（支援 `自動 / 120Hz / 90Hz / 60Hz`）
  - 即時 **曲面影院弧度（0%–100%）**、**虛擬觀看距離（1.5m–5.0m）**、**畫面縮放（0.6x–1.8x）**、**光學 HFOV 微調（原生 43.5°）** 與 **RayNeo SDF 圓角電影院窗口**
  - **System HDR600 (700 nits Max)**：雙緩衝非純黑像素過濾亮度分析 + 軟拐點高光壓縮 + 時空 TPDF FRC 抖動
  - **StarV View 開放式空間音訊（AAC2408 + AW88166）**：重構零死碼、非阻塞生命週期、RT-safe 4 段 EQ + 1.22× Mid/Side + 650Hz bs2b + `tanh` 軟限幅 + 40ms 淡入，支援 **0 DoF 固定聲場 / 3 DoF 頭部追蹤聲場**。

---

## Core Technologies / 核心技術

| Component | Technology | Role |
|---|---|---|
| **500Hz USB/HID Driver** | Native C (`IOKit` `IOUSBHostDevice` / `IOHIDManager`) | 4-URB `ReadPipeAsync` zero-drop 500Hz streaming + USB hotplug (zero `libusb`/Python) |
| **500Hz Sensor Fusion** | Swift (`Madgwick6DoF`, `StarVNativeIMU`) | Dynamic startup beta, gravity-magnitude shock gating, online EMA bias tracking, exclusive endpoint lock |
| **3DoF Tracking** | Swift (`HeadTracker3DoF`) | 500Hz motion-to-photon prediction, Hermite smoothstep SLERP, deadzones, Horizon Lock, Pitch Recenter, optional UDP fallback |
| **Virtual Display** | macOS `CGVirtualDisplay` SPI + `SkyLight` HDR | `16:9` / `21:9` / `16:9 × 3` virtual displays up to **120Hz** with HDR600 P3 metadata |
| **Screen Capture & Metal** | `ScreenCaptureKit` + `Metal` | Zero-copy `CVMetalTexture`, real-time curved cinema mesh, SDF rounded corners, double-buffered HDR600 + TPDF FRC |
| **Open-Ear Spatial Audio** | `CoreAudio` Process Tap + Custom DSP | Tailored for StarV View dual **AAC2408 + AW88166** (0 DoF & 3 DoF modes) |
| **Control Center UI** | `SwiftUI` + `NSGlassEffectView` | Native macOS 26 Liquid Glass UI with live 500Hz/120Hz telemetry & debug console |

---

## Project Architecture / 專案架構

```text
StarVBridge/
├── Step1_MetalQuad/              # Stage 1 prototype: Metal 3D quad + UDP receiver
├── Step2_VirtualDisplay/         # Stage 2 prototype: CGVirtualDisplay SPI test
└── Step3_StarVBridge/            # Production StarVBridge.app (v3.0.0 modular architecture)
    ├── Assets/                   # AppIcon.png (1024×1024) & AppIcon.icns
    ├── Bridging/                 # CGVirtualDisplaySPI.h, StarVUSBDriver.{h,c}
    ├── Sources/
    │   ├── Core/                 # StarVConfig, StarVPreferences, DiagnosticsLog, HotKeyManager
    │   ├── IMU/                  # StarVProtocol, Madgwick6DoF, StarVNativeIMU, HeadTracker3DoF
    │   ├── Display/              # VirtualDisplayManager, CaptureSlot, MetalSpaceRenderer
    │   ├── Audio/                # StarVSpatialAudioEngine (AAC2408 + AW88166)
    │   ├── UI/                   # StarVAppState, LiquidGlassComponents, ControlPanelView
    │   └── App/                  # AppDelegate, main
    ├── CLI/                      # StarVIMUCLI.swift (standalone 500Hz CLI replacing Python)
    ├── Info.plist
    └── build_and_run.sh
```

```mermaid
flowchart LR
    A["StarV View AR Glasses<br/>(XGG010C · USB + 1080p120)"] -->|"500Hz 64-byte IMU<br/>(IOKit 4-URB ReadPipeAsync)"| B["StarVNativeIMU + Madgwick6DoF<br/>(In-Process Swift)"]
    B -->|"Zero-Hop Quat + ω"| C["HeadTracker3DoF<br/>(500Hz Prediction + Smoothstep)"]
    D["CGVirtualDisplay(s)<br/>(60/90/120Hz · SDR/HDR600)"] -->|"SCStream CVMetalTexture"| E["MetalSpaceRenderer<br/>(Curved Mesh + SDF + HDR600 FRC)"]
    C -->|"3DoF View Matrix"| E
    E -->|"Borderless Fullscreen<br/>(1920×1080 @ 120Hz)"| A
```

---

## Requirements / 系統需求

| Category | Requirement | Notes / 備註 |
|---|---|---|
| **macOS** | macOS 14.2+ (Apple Silicon); **macOS 26+ for native Liquid Glass** | Automatically falls back to `.ultraThinMaterial` on macOS 14.2–15 |
| **Permissions** | **Screen & System Audio Recording** (`螢幕與系統音訊錄製`) | No `sudo`, no Python, no `libusb` required |
| **Hardware** | StarV View AR Glasses (`XGG010C`, `1920×1080 @ 120Hz`) | USB-C port/cable supporting DisplayPort Alt Mode + USB data |
| **Build Tools (Source)** | Xcode / Command Line Tools (`clang`, `swiftc`, `codesign`) | Only required if building from source |

---

## Download & Quick Start / 下載與快速開始

### Option A — Prebuilt App (Recommended) / 直接下載封裝好的 `.app`

1. Download **`StarVBridge_v3.0.0.zip`** from the [Releases](https://github.com/hobert03/StarVBridge/releases) page and unzip `StarVBridge.app`.
2. Remove macOS Gatekeeper quarantine (first time only / 首次解除隔離)：
   ```bash
   xattr -cr /path/to/StarVBridge.app
   ```
3. Plug in your **StarV View** glasses and double-click **`StarVBridge.app`**.
4. Grant **Screen & System Audio Recording** (`螢幕與系統音訊錄製`) permission when prompted, then relaunch. Keep glasses still for ~0.4s for 500Hz gyro bias auto-calibration.

### Option B — Build from Source / 從原始碼編譯

```bash
cd StarVBridge/Step3_StarVBridge
./build_and_run.sh
```

> **Optional CLI Usage**: If you ever want standalone terminal 500Hz IMU inspection or UDP streaming (replacing the old `mac_starv_imu.py`), run the bundled Swift CLI inside the app:
> ```bash
> StarVBridge.app/Contents/MacOS/starv-imu --list
> StarVBridge.app/Contents/MacOS/starv-imu --freq 500
> ```

---

## Controls & Shortcuts / 操作與快捷鍵

| Shortcut | Action | Scope |
|---|---|---|
| `Ctrl + Opt + R` | Recenter View / 置中畫面 (Yaw or Yaw+Pitch) | Global Hotkey |
| `Ctrl + Opt + 1 / 2 / 3` | Switch `16:9` / `21:9` / `16:9 × 3` | Global Hotkey |
| `Ctrl + Opt + H` | Toggle System HDR600 (700 nits Max + FRC) | Global Hotkey |
| `Ctrl + Opt + A` | Toggle StarV View Open-Ear Spatial Audio | Global Hotkey |
| `Ctrl + Opt + M` | Cycle 3DoF Stabilization Mode (Standard / Smooth / Vehicle / 0DoF) | Global Hotkey |
| `Ctrl + Opt + C` | Recalibrate 500Hz Gyro Bias / 重新校準陀螺儀零偏 | Global Hotkey |
| `Space` / `R` / `+` / `-` / `Q` | Recenter / Zoom / Quit | Preview Window |

---

## Project Status / 專案狀態

- **Current Version**: `v3.0.0` (Swift Native 500Hz + Liquid Glass)
- **Tracking**: `3DoF` (500Hz Yaw / Pitch / Roll + Motion Prediction)
- **6DoF**: Not implemented

---

## Disclaimer / 免責聲明

- **StarVBridge** is an **unofficial community project** and is **not affiliated with, endorsed by, or associated with StarV / MEIZU / MYVU or its parent company**.
- **StarV View** is third-party hardware; all product names, logos, and trademarks belong to their respective owners.
- Use of private macOS `CGVirtualDisplay` / `SkyLight` APIs is at your own risk.

---

## Credits & Development / 開發與致謝

- **Google Antigravity**: `StarVBridge` V2 & V3 architecture, native Swift 500Hz IOKit USB/HID driver, macOS 26 Liquid Glass UI, 120Hz Metal curved cinema renderer, and StarV View DSP refactoring.
- **Gemini Tasks**: V1 Python IMU Driver prototype and V2 debugging.
- **Gemini Chat**: Architecture design and technical guidance.
- **Project Maintainer (`hobert03`)**: Project direction, hardware testing, and integration.

---

## License / 授權條款

This project is licensed under the **MIT License** — see the [LICENSE](./LICENSE) file for details.  
本專案採用 **MIT License** 授權（Copyright © 2026 hobert03），詳情請參閱 [LICENSE](./LICENSE)。
