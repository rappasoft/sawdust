#!/bin/sh
# Redraws AppIcon.icns from icon.swift. Run it after changing the drawing.
set -eu
cd "$(dirname "$0")"
work=$(mktemp -d)
swift icon.swift "$work/icon.png"
mkdir "$work/AppIcon.iconset"
for size in 16 32 128 256 512; do
  double=$((size * 2))
  sips -z "$size" "$size" "$work/icon.png" --out "$work/AppIcon.iconset/icon_${size}x${size}.png" >/dev/null
  sips -z "$double" "$double" "$work/icon.png" --out "$work/AppIcon.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$work/AppIcon.iconset" -o AppIcon.icns
echo "wrote $PWD/AppIcon.icns"
