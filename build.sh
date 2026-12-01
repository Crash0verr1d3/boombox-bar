#!/bin/zsh
# Build BoomboxBar.app and install it to ~/Applications.
set -euo pipefail
cd "${0:A:h}"

APP=build/BoomboxBar.app
rm -rf build && mkdir -p "$APP/Contents/MacOS"

swiftc -O -swift-version 5 -parse-as-library \
  -target arm64-apple-macosx26.0 \
  Sources/BoomboxBar.swift -o "$APP/Contents/MacOS/BoomboxBar"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.boomboxbar</string>
  <key>CFBundleName</key><string>BoomboxBar</string>
  <key>CFBundleExecutable</key><string>BoomboxBar</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSUIElement</key><true/>
  <key>NSBluetoothAlwaysUsageDescription</key><string>BoomboxBar talks to your JBL speaker over Bluetooth.</string>
</dict></plist>
EOF

codesign --force --sign - "$APP"

if [[ "${1:-}" == "--install" ]]; then
  pkill -x BoomboxBar 2>/dev/null || true
  rm -rf ~/Applications/BoomboxBar.app
  cp -R "$APP" ~/Applications/
  open ~/Applications/BoomboxBar.app
  echo "Installed to ~/Applications/BoomboxBar.app"
fi
