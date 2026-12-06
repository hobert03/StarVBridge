#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

mkdir -p build
swiftc -O -target arm64-apple-macosx14.0 -module-cache-path /tmp/swift_modcache \
  -framework Cocoa -framework Metal -framework MetalKit -framework CoreGraphics \
  main.swift -o build/Step1_MetalQuad

echo "Built: $(pwd)/build/Step1_MetalQuad"
echo "Running Step 1..."
exec ./build/Step1_MetalQuad
