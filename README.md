# StarVBridge

An unofficial, experimental open-source macOS project that brings **3DoF head tracking** and **virtual multi-display** support to **StarV View** AR glasses.

這是一個非官方、實驗性的開源 macOS 專案，讓 **StarV View** AR 眼鏡喺 macOS 上實現 **3DoF 頭部追蹤** 同 **虛擬多螢幕** 顯示體驗。

> **AI Content Notice / Gemini AI 內容標示**  
> This project and its documentation contain **Gemini AI-generated content**, including contributions from **Google Antigravity**, **Gemini Tasks**, and **Gemini Chat** (see [Credits & Development](#credits--development--開發與致謝)).  
> 本專案程式碼與文件包含 **Gemini AI** 生成及輔助開發內容，當中包括 **Google Antigravity**、**Gemini Tasks** 及 **Gemini Chat**。

---

## Table of Contents / 目錄

- [Project Introduction / 專案簡介](#project-introduction--專案簡介)
- [Project Architecture / 專案架構](#project-architecture--專案架構)
- [Features / 目前功能](#features--目前功能)
- [Requirements / 系統需求](#requirements--系統需求)
- [Installation & Usage / 安裝與使用流程](#installation--usage--安裝與使用流程)
- [Controls & Shortcuts / 操作與快捷鍵](#controls--shortcuts--操作與快捷鍵)
- [Troubleshooting / 常見問題排解](#troubleshooting--常見問題排解)
- [Project Status / 專案狀態](#project-status--專案狀態)
- [Disclaimer / 免責聲明](#disclaimer--免責聲明)
- [Credits & Development / 開發與致謝](#credits--開發與致謝)
- [License / 授權條款](#license--授權條款)

---

## Project Introduction / 專案簡介

**StarVBridge** bridges the StarV View AR glasses' USB HID IMU sensor stream to a native macOS Metal virtual workspace without relying on official Windows/Android runtime software.

### Core Technologies / 核心技術

| Component | Technology | Role |
|---|---|---|
| **USB HID & IMU Driver** | Python (`pyusb`, `libusb-1.0`) | Claims USB HID interfaces, initializes IMU streaming, parses 64-byte accelerometer/gyroscope packets |
| **Sensor Fusion** | Python (`Madgwick6DoF`) | Performs 6-axis IMU fusion with startup gyro bias calibration to output 3DoF orientation |
| **IPC Transport** | UDP (`127.0.0.1:29555`) | Streams little-endian `4 × float32` quaternions `(w, x, y, z)` at ~100 Hz |
| **Virtual Display** | macOS `CGVirtualDisplay` SPI | Creates `16:9`, `21:9`, or triple `16:9` virtual macOS displays |
| **Screen Capture** | `ScreenCaptureKit` (`SCStream`) | Captures virtual display frames into `CVMetalTexture` |
| **3DoF Renderer & UI** | Swift, `Metal`, `MetalKit`, `Cocoa` | Renders 3DoF-stabilized virtual screens onto the StarV View display with an AppKit control panel |

---

## Project Architecture / 專案架構

StarVBridge preserves a three-stage incremental architecture inside `StarVBridge/`:

| Stage | Directory | Purpose / 用途 |
|---|---|---|
| **Step 1** | `StarVBridge/Step1_MetalQuad` | Metal 3D quad rendering + UDP quaternion receiver prototype (renders a test pattern) |
| **Step 2** | `StarVBridge/Step2_VirtualDisplay` | Minimal `CGVirtualDisplay` private SPI verification tool |
| **Step 3** | `StarVBridge/Step3_StarVBridge` | Full macOS app integrating Virtual Displays, `ScreenCaptureKit`, Metal 3DoF rendering, and the `StarVBridge` control panel |

### System Data Flow / 系統資料流

```mermaid
flowchart LR
    A["StarV View AR Glasses<br/>(USB HID + Display)"] -->|"64-byte IMU Packets<br/>(USB Bulk/Interrupt)"| B["mac_starv_imu.py<br/>(pyusb + Madgwick6DoF)"]
    B -->|"UDP 127.0.0.1:29555<br/>4x float32 (w, x, y, z)"| C["Step3_StarVBridge.app<br/>(UDPQuaternionReceiver)"]
    D["macOS Virtual Display(s)<br/>(CGVirtualDisplay)"] -->|"SCStream BGRA Frames"| E["StarVBridgeRenderer<br/>(ScreenCaptureKit + Metal)"]
    C -->|"3DoF View Matrix<br/>+ Anti-Motion-Sickness"| E
    E -->|"Borderless Fullscreen<br/>(1920x1080)"| A
```

### Python Driver vs. Swift App Division / 分工說明

1. **Python IMU Driver (`mac_starv_imu.py`)**  
   - Discovers the StarV View USB device, detaches kernel HID drivers if active, and sends initialization packets (`set_imu`, `open_hid_data`, `set_imu_frequency`).
   - Calibrates gyroscope zero-rate bias while stationary, runs `Madgwick6DoF` sensor fusion, and streams little-endian `4 × float32` `(w, x, y, z)` quaternions to `127.0.0.1:29555`.
2. **Swift macOS Application (`Step3_StarVBridge`)**  
   - Listens on UDP port `29555`, applies axis mapping and smoothing/stabilization, creates virtual display(s), captures them via `ScreenCaptureKit`, and renders them in a `Metal` 3DoF viewport locked onto the StarV View external screen.

---

## Features / 目前功能

- **StarV View USB HID IMU Communication**: Native macOS `libusb` / `pyusb` IMU initialization and packet parsing (default 100 Hz).
- **3DoF Head Tracking**: Real-time Yaw, Pitch, and Roll orientation tracking via quaternion-based `Madgwick6DoF` fusion.
- **macOS Virtual Displays**:
  - `16:9` Single Screen (`1920×1080`)
  - `21:9` Ultrawide (`2560×1080`)
  - `16:9 × 3` Triple Virtual Displays (Left / Center / Right curved layout)
- **Automatic StarV View Identification & Unmirroring**: Automatically detects external displays matching `XGG`, `StarV`, `MYVU`, or `View` (e.g., `XGG010C`), exits macOS Mirror Mode if enabled, and locks a borderless `.screenSaver`-level viewport onto the glasses.
- **Manual Display Selection & Re-lock**: Built-in output display status indicator, target display selector dropdown, and **重鎖眼鏡 (Re-lock)** button in the control panel.
- **Anti-Motion-Sickness & Comfort Controls**:
  - Three modes: **標準 3DoF (Standard)**, **防抖平滑 (Smooth)**, **防暈車浪 (Vehicle)**
  - Adjustable transition smoothness (`0%–100%`)
  - Horizon roll lock (`鎖定水平線`) and gentle vehicle yaw follow (`行車緩慢跟隨`)
  - Adjustable virtual screen scale (`0.60x–1.60x`)

> **Note**: Only **3DoF** orientation tracking is supported. **6DoF** and camera-based positional tracking are **not implemented**.

---

## Requirements / 系統需求

| Category | Requirement | Notes / 備註 |
|---|---|---|
| **macOS** | macOS 14.0 (Sonoma) or later | `Info.plist` sets `LSMinimumSystemVersion` to `14.0`; `build_and_run.sh` targets `arm64-apple-macosx14.0` (Apple Silicon). Intel Mac compatibility: *To be confirmed / 待確認* |
| **Xcode / CLT** | Xcode Command Line Tools (`swiftc`, `codesign`) | Required to compile the Swift stages |
| **Python** | Python 3.10+ recommended | `mac_starv_imu.py` uses `int \| None` type union syntax (requires Python 3.10+ unless modified). Exact tested Python version: *To be confirmed / 待確認* |
| **Packages** | `libusb`, `pyusb` | Install via `brew install libusb && pip3 install pyusb` |
| **Permissions** | `sudo` (root) + **Screen Recording** (`螢幕與系統音訊錄製`) | `sudo` is needed for USB HID interface access; Screen Recording is needed for `ScreenCaptureKit` |
| **Hardware** | StarV View AR Glasses (e.g., `XGG010C`, `1920×1080`) | Must be connected via a USB-C port/cable supporting both **DisplayPort Alt Mode** and **USB data** |

---

## Installation & Usage / 安裝與使用流程

### Install Dependencies (First Time Only) / 安裝依賴套件（首次使用）

```bash
brew install libusb
pip3 install pyusb
```

### Step 1 — Connect StarV View / 連接眼鏡

1. Connect your **StarV View** AR glasses to your Mac via USB-C.
2. Confirm macOS recognizes both the external display (System Settings → Displays) and the USB device.

### Step 2 — Start IMU Driver / 啟動 IMU 驅動

Open Terminal, navigate to the StarVBridge root directory, and start the Python IMU driver:

```bash
cd [StarVBridge 的路徑]
sudo python3 mac_starv_imu.py
```

Wait until you see `Streaming 3DoF quaternions to UDP 127.0.0.1:29555` and live `YPR=(...) deg` output.

> **Important**: Keep the glasses stationary for ~0.5 seconds during startup so the gyro bias calibration completes cleanly, and **wait ~0.5 seconds** after the stream starts before launching the Swift app.

### Step 3 — Build StarVBridge App (Optional) / 編譯應用程式 （選用）

In a second Terminal tab/window (after waiting ~0.5 seconds from Step 2):

```bash
cd [StarVBridge 的路徑]/StarVBridge/Step3_StarVBridge
./build_and_run.sh
```

If already built, you can also launch `build/Step3_StarVBridge.app` manually after starting `mac_starv_imu.py`.

### Step 4 — Verify Stage Prototypes (Optional) / 單獨測試前置階段（選用）

If you need to debug rendering or virtual display creation separately:

```bash
# Stage 1: Metal Quad + UDP IMU test
cd [StarVBridge 的路徑]/StarVBridge/Step1_MetalQuad && ./build_and_run.sh

# Stage 2: Virtual Display SPI test
cd [StarVBridge 的路徑]/StarVBridge/Step2_VirtualDisplay && ./build_and_run.sh
```

### Step 5 - Launch StarVBridge App / 啟動應用程式

Open /StarVBridge/Step3_StarVBridge.app

### Step 6 — Grant Permissions / 授予系統權限

On first launch, macOS will prompt for **Screen Recording** (`螢幕與系統音訊錄製`) permission:

1. Open **System Settings → Privacy & Security → Screen & System Audio Recording** (`系統設定 → 隱私權與安全性 → 螢幕與系統音訊錄製`).
2. Enable **StarVBridge** (`Step3_StarVBridge`).
3. Quit and relaunch `Step3_StarVBridge.app` for the permission to take effect.

### Step 6 — Start Using / 開始使用

Verify the following in the **StarVBridge** control panel:

- **IMU Status**: `IMU：已連接 · 3DoF 運作正常` (green indicator)
- **Output Display**: `輸出螢幕：已鎖定「...」(1920×1080)` (green indicator)
- **Screen Recording**: `螢幕錄製權限：已授權`
- **StarV View Glasses**: Displays the 3DoF-stabilized macOS virtual desktop.

---

## Controls & Shortcuts / 操作與快捷鍵

| Shortcut | Action | Scope |
|---|---|---|
| `Ctrl + Opt + R` | Recenter Yaw (置中畫面) | Global Hotkey |
| `Ctrl + Opt + 1` | Switch to `16:9` (1920×1080) | Global Hotkey |
| `Ctrl + Opt + 2` | Switch to `21:9` (2560×1080) | Global Hotkey |
| `Ctrl + Opt + 3` | Switch to `16:9 × 3` Multi-Screen | Global Hotkey |
| `Space` / `R` | Recenter Yaw | When 3DoF window focused |
| `1` / `2` / `3` | Switch Display Mode | When 3DoF window focused |
| `+` / `-` | Zoom In / Zoom Out (`0.60x–1.60x`) | When 3DoF window focused |
| `Q` / `Esc` | Quit StarVBridge | When 3DoF window focused |

---

## Troubleshooting / 常見問題排解

- **StarV View 無法識別 (Display or USB not detected)**
  - Ensure your USB-C cable supports both **USB 2.0/3.x data** and **DisplayPort Alt Mode** (charge-only cables will not work).
  - Run `sudo python3 mac_starv_imu.py --list` to inspect connected USB VID/PIDs, then pass `--vid 0xXXXX --pid 0xYYYY` explicitly if auto-detection misses the device.
- **USB HID connection failed (`pyusb` / `libusb` errors)**
  - Verify `libusb` and `pyusb` are installed (`brew install libusb && pip3 install pyusb`).
  - Run `mac_starv_imu.py` with `sudo` so `libusb` can detach macOS's kernel HID driver and claim interfaces.
- **IMU 無法連接 (`IMU：等待 UDP 127.0.0.1:29555...`)**
  - Confirm `mac_starv_imu.py` is running and printing `YPR=(...) deg` packets before launching `Step3_StarVBridge.app`.
  - Check that no other process is bound to UDP port `29555`.
- **3DoF 沒有反應或漂移 (No 3DoF response or drift)**
  - Keep the glasses still for ~0.5–1 second when starting `mac_starv_imu.py` so gyro bias calibration finishes.
  - Press `Ctrl + Opt + R` (or click **置中畫面**) to recenter the yaw orientation.
- **Virtual Display 無法建立 (Virtual Display creation fails)**
  - Confirm you are running macOS 14.0+ on Apple Silicon (or test `Step2_VirtualDisplay` to isolate `CGVirtualDisplay` SPI behavior).
  - Check `ScreenCaptureKit` logs in Terminal if virtual displays are created but show a grid placeholder.
- **Screen Recording permission 未授權 (Black/grid screen instead of desktop)**
  - Click **前往授權** in the control panel, enable **StarVBridge** under **Screen & System Audio Recording**, and completely quit and restart the app.
- **App 無法正常啟動或編譯失敗 (Build or launch failure)**
  - If `swiftc` fails with `redefinition of module 'SwiftBridging'` due to duplicate modulemaps in `/Library/Developer/CommandLineTools/usr/include/swift/`, remove the stale `module.modulemap` or reinstall Xcode Command Line Tools, then re-run `./build_and_run.sh`.
  - If `Step3_StarVBridge.app` locks onto the MacBook Air screen instead of StarV View, use the **輸出螢幕** dropdown or **重鎖眼鏡** button in the control panel, and ensure macOS Displays is not stuck in Mirror Mode.

---

## Project Status / 專案狀態

- **Current Version**: `V2`
- **Current Tracking**: `3DoF` (Yaw / Pitch / Roll)
- **6DoF**: **Not implemented**
- **Camera-based Positional Tracking**: **Not implemented**

> This is an active experimental project under ongoing development. Behavior and APIs may change across versions.

---

## Disclaimer / 免責聲明

- **StarVBridge** is an **unofficial community project** and is **not affiliated with, endorsed by, or associated with StarV or its parent company**.
- **StarV View** is third-party hardware; all product names, logos, and trademarks belong to their respective owners.
- Use of `sudo` for USB HID access and private macOS `CGVirtualDisplay` APIs is at your own risk.

---

## Credits & Development / 開發與致謝

- **Google Antigravity**: `SpaceWalkerProto` V2 architecture and primary Swift/Metal/Virtual Display implementation.
- **Gemini Tasks**: V1 Python IMU Driver (`mac_starv_imu.py`) development and V2 debugging.
- **Gemini Chat**: Architecture design and technical guidance.
- **Project Maintainer**: Project direction, hardware testing, and integration.

---

## License / 授權條款

This project is licensed under the **MIT License** — see the [LICENSE](./LICENSE) file for details.  
本專案採用 **MIT License** 授權（Copyright © 2026 hobert03），詳情請參閱 [LICENSE](./LICENSE)。

> **Third-Party Dependencies / 第三方依賴聲明**  
> The MIT License applies only to the StarVBridge source files in this repository and **does not cover third-party dependencies** (such as `libusb`, `pyusb`, or Apple system frameworks), which remain governed by their own respective licenses.  
> MIT License 僅適用於本專案本身之程式碼與文件，**不涵蓋第三方依賴項目**（例如 `libusb`、`pyusb` 等），第三方依賴仍須遵守各自原有嘅授權條款。
