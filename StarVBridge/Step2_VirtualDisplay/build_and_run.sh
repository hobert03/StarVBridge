#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

mkdir -p build
swiftc -O -target arm64-apple-macosx14.0 -module-cache-path /tmp/swift_modcache \
  -import-objc-header CGVirtualDisplaySPI.h \
  -framework Foundation -framework CoreGraphics \
  main.swift -o build/Step2_VirtualDisplay

echo "Built: $(pwd)/build/Step2_VirtualDisplay"
echo "Running Step 2..."
exec ./build/Step2_VirtualDisplay
