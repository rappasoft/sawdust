#!/bin/sh
# Builds Sawdust.app next to this script, or into OUT (OUT=/Applications installs it). Needs the Xcode
# command line tools.
set -eu
cd "$(dirname "$0")"
name="Sawdust"
bundle_id="${BUNDLE_ID:-local.sawdust}"
out="${OUT:-.}"  # where the app is put; tests build somewhere else
app="$out/$name.app/Contents"
rm -rf "$out/$name.app"
mkdir -p "$app/MacOS" "$app/Resources"
# built for macOS 14, so nothing newer slips in unnoticed
xcrun swiftc -O -parse-as-library -target "$(uname -m)-apple-macosx14.0" App.swift -o "$app/MacOS/$name"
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
# ad hoc by default; set SIGN_IDENTITY to sign with one of your own identities instead
codesign --force --sign "${SIGN_IDENTITY:--}" "$out/$name.app"
echo "built $out/$name.app"
# the window's own logic against a stand-in for the script: no window, nothing outside a temporary folder
"$app/MacOS/$name" --selftest
