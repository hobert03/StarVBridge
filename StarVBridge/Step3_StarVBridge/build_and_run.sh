#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

APP_DIR="build/Step3_StarVBridge.app"
mkdir -p "${APP_DIR}/Contents/MacOS"
cp Info.plist "${APP_DIR}/Contents/Info.plist"

swiftc -O -target arm64-apple-macosx14.0 -module-cache-path /tmp/swift_modcache \
  -import-objc-header CGVirtualDisplaySPI.h \
  -framework Cocoa -framework Metal -framework MetalKit \
  -framework CoreGraphics -framework CoreVideo -framework CoreMedia \
  -framework ScreenCaptureKit -framework Carbon \
  main.swift -o "${APP_DIR}/Contents/MacOS/Step3_StarVBridge"

codesign --force --deep --sign - "${APP_DIR}"

echo "Built: $(pwd)/${APP_DIR}"
echo "Launching Step3_StarVBridge.app via LaunchServices (for Screen Recording TCC)..."
open -n "${APP_DIR}"
