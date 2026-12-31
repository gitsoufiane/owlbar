#!/bin/bash
# Builds Owlbar.app next to this script and runs the self-test.
set -euo pipefail
cd "$(dirname "$0")"
app=Owlbar.app
version="${OWLBAR_VERSION:-$(cat ../VERSION)}"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT
helper_version="helper-$(shasum -a 256 SMC.swift FanHelperMain.swift | shasum -a 256 | cut -c1-12)"
version_file="$tmpdir/HelperVersion.swift"
printf 'let owlbarHelperVersion = "%s"\n' "$helper_version" > "$version_file"
iconset="$tmpdir/AppIcon.iconset"
swift icon/make_icon.swift "$iconset"
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.soufiane.owlbar</string>
  <key>CFBundleName</key><string>Owlbar</string>
  <key>CFBundleExecutable</key><string>Owlbar</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
EOF
swiftc -O -warnings-as-errors -target arm64-apple-macosx14.0 SMC.swift FanHelperMain.swift "$version_file" -o "$app/Contents/MacOS/OwlbarFan"
swiftc -O -warnings-as-errors -target arm64-apple-macosx14.0 "$version_file" SMC.swift SystemInfo.swift FanControl.swift Sampler.swift Processes.swift Updater.swift main.swift -o "$app/Contents/MacOS/Owlbar"
codesign --force --sign - "$app/Contents/MacOS/OwlbarFan"
codesign --force --sign - "$app"
[ -n "${OWLBAR_SKIP_SELF_TEST:-}" ] || "$app/Contents/MacOS/Owlbar" --self-test
