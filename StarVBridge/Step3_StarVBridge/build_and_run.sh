#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

NO_LAUNCH=0
if [[ "${1:-}" == "--build-only" ]]; then
  NO_LAUNCH=1
fi

BUILD_DIR="build"
OBJ_DIR="${BUILD_DIR}/obj"
APP_DIR="${BUILD_DIR}/StarVBridge.app"
MOD_CACHE="/tmp/swift_modcache_starv"

rm -rf "${APP_DIR}" "${BUILD_DIR}/Step3_StarVBridge.app"
mkdir -p "${OBJ_DIR}" "${APP_DIR}/Contents/MacOS" "${APP_DIR}/Contents/Resources" "${MOD_CACHE}"
cp Info.plist "${APP_DIR}/Contents/Info.plist"
if [[ -f "Assets/AppIcon.icns" ]]; then
  cp "Assets/AppIcon.icns" "${APP_DIR}/Contents/Resources/AppIcon.icns"
fi

SDK_PATH="$(xcrun --show-sdk-path)"

echo "[1/3] Compiling native IOKit 500Hz USB/HID driver (C)..."
clang -O2 -Wall -Wextra -Werror \
  -target arm64-apple-macosx14.2 \
  -isysroot "${SDK_PATH}" \
  -c Bridging/StarVUSBDriver.c \
  -o "${OBJ_DIR}/StarVUSBDriver.o"

echo "[2/3] Compiling StarVBridge.app (macOS 26 Liquid Glass + 500Hz Swift IMU)..."
swiftc -O \
  -target arm64-apple-macosx14.2 \
  -sdk "${SDK_PATH}" \
  -module-cache-path "${MOD_CACHE}" \
  -import-objc-header Bridging/StarVBridge-Bridging.h \
  -I Bridging \
  "${OBJ_DIR}/StarVUSBDriver.o" \
  Sources/Core/StarVConfig.swift \
  Sources/Core/DiagnosticsLog.swift \
  Sources/Core/HotKeyManager.swift \
  Sources/IMU/StarVProtocol.swift \
  Sources/IMU/Madgwick6DoF.swift \
  Sources/IMU/HeadTracker3DoF.swift \
  Sources/IMU/StarVNativeIMU.swift \
  Sources/Display/VirtualDisplayManager.swift \
  Sources/Display/CaptureSlot.swift \
  Sources/Display/MetalSpaceRenderer.swift \
  Sources/Audio/StarVSpatialAudioEngine.swift \
  Sources/UI/AppState.swift \
  Sources/UI/LiquidGlassComponents.swift \
  Sources/UI/ControlPanelView.swift \
  Sources/UI/ControlPanelWindowController.swift \
  Sources/App/AppDelegate.swift \
  Sources/App/main.swift \
  -framework Cocoa -framework SwiftUI \
  -framework Metal -framework MetalKit -framework QuartzCore \
  -framework CoreGraphics -framework CoreVideo -framework CoreMedia \
  -framework ScreenCaptureKit -framework Carbon \
  -framework CoreAudio -framework AudioToolbox -framework AVFoundation -framework Accelerate \
  -framework IOKit \
  -o "${APP_DIR}/Contents/MacOS/StarVBridge"

echo "[3/3] Bundling standalone Swift 500Hz IMU CLI inside StarVBridge.app..."
swiftc -O \
  -target arm64-apple-macosx14.2 \
  -sdk "${SDK_PATH}" \
  -module-cache-path "${MOD_CACHE}" \
  -import-objc-header Bridging/StarVBridge-Bridging.h \
  -I Bridging \
  "${OBJ_DIR}/StarVUSBDriver.o" \
  Sources/Core/StarVConfig.swift \
  Sources/Core/DiagnosticsLog.swift \
  Sources/IMU/StarVProtocol.swift \
  Sources/IMU/Madgwick6DoF.swift \
  Sources/IMU/StarVNativeIMU.swift \
  CLI/StarVIMUCLI.swift \
  -framework Foundation -framework QuartzCore -framework IOKit \
  -o "${APP_DIR}/Contents/MacOS/starv-imu"

codesign --force --deep --sign - "${APP_DIR}"

echo ""
echo "Packaged App : $(pwd)/${APP_DIR}"
echo "Bundled CLI  : $(pwd)/${APP_DIR}/Contents/MacOS/starv-imu"

if [[ "${NO_LAUNCH}" -eq 0 ]]; then
  echo "Launching StarVBridge.app via LaunchServices..."
  open -n "${APP_DIR}"
fi
