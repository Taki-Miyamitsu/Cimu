#!/bin/zsh
# Builds Cimu.app (universal: Apple Silicon + Intel) next to this script.
set -euo pipefail
cd "$(dirname "$0")"
APP=build/Cimu.app
rm -rf build && mkdir -p "$APP/Contents/MacOS"
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -target $arch-apple-macos13.0 Sources/main.swift -o build/Cimu-$arch
done
lipo -create build/Cimu-arm64 build/Cimu-x86_64 -output "$APP/Contents/MacOS/Cimu"
rm build/Cimu-arm64 build/Cimu-x86_64
cp Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"
echo "Built $PWD/$APP"
