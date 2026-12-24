#!/bin/sh
# Builds Sawdust.app next to this script. Needs the Xcode command line tools.
set -eu
cd "$(dirname "$0")"
name="Sawdust"
bundle_id="${BUNDLE_ID:-local.sawdust}"
app="$name.app/Contents"
rm -rf "$name.app"
mkdir -p "$app/MacOS" "$app/Resources"
xcrun swiftc -O -parse-as-library App.swift -o "$app/MacOS/$name"
cp sawdust AppIcon.icns "$app/Resources/"
cat > "$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>$name</string>
  <key>CFBundleIdentifier</key><string>$bundle_id</string>
  <key>CFBundleName</key><string>$name</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
</dict></plist>
PLIST
codesign --force --sign - "$name.app"
echo "built $PWD/$name.app"
