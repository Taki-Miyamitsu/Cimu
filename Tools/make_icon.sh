#!/bin/zsh
# Regenerates Resources/AppIcon.icns (and Resources/AppIcon.png) from Tools/make_icon.swift.
set -euo pipefail
cd "$(dirname "$0")/.."
TMP=$(mktemp -d)
swiftc -swift-version 5 Tools/make_icon.swift -o "$TMP/make_icon"
"$TMP/make_icon" "$TMP/icon_1024.png"
SET="$TMP/AppIcon.iconset"; mkdir "$SET"
for s in 16 32 128 256 512; do
  sips -z $s $s "$TMP/icon_1024.png" --out "$SET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$TMP/icon_1024.png" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$SET" -o Resources/AppIcon.icns
sips -z 512 512 "$TMP/icon_1024.png" --out Resources/AppIcon.png >/dev/null
rm -rf "$TMP"
echo "Wrote Resources/AppIcon.icns and Resources/AppIcon.png"
