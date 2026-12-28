#!/bin/bash
# Builds Stats.app next to this script and runs the self-test.
set -euo pipefail
cd "$(dirname "$0")"
app=Stats.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
iconset="$(mktemp -d)/AppIcon.iconset"
swift icon/make_icon.swift "$iconset"
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
cat > "$app/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.soufiane.stats</string>
  <key>CFBundleName</key><string>Stats</string>
  <key>CFBundleExecutable</key><string>Stats</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
EOF
swiftc -O -warnings-as-errors -target arm64-apple-macosx14.0 Sampler.swift main.swift -o "$app/Contents/MacOS/Stats"
codesign --force --sign - "$app"
"$app/Contents/MacOS/Stats" --self-test
