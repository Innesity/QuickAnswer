#!/bin/zsh
# Builds QuickAnswer.app into ./build and (optionally) installs it into /Applications.
# Usage: ./build.sh            -> build only
#        ./build.sh install    -> build + copy to /Applications + launch
set -euo pipefail
cd "$(dirname "$0")"

APP="build/QuickAnswer.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 \
  -target arm64-apple-macos13.0 \
  -o "$APP/Contents/MacOS/QuickAnswer" \
  Sources/*.swift

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>QuickAnswer</string>
  <key>CFBundleDisplayName</key><string>QuickAnswer</string>
  <key>CFBundleIdentifier</key><string>local.quickanswer.app</string>
  <key>CFBundleExecutable</key><string>QuickAnswer</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP"
echo "Built $APP"

if [[ "${1:-}" == "install" ]]; then
  pkill -x QuickAnswer 2>/dev/null || true
  rm -rf /Applications/QuickAnswer.app
  cp -R "$APP" /Applications/
  open /Applications/QuickAnswer.app
  echo "Installed to /Applications/QuickAnswer.app"
fi
