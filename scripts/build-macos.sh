#!/usr/bin/env bash
# Build PWASim.app (release) into pwasim/build/. Usage: scripts/build-macos.sh [--run]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/PWASim.app"
cd "$ROOT/macos"
swift build -c release
BIN="$(swift build -c release --show-bin-path)/PWASim"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/PWASim"
cp "$ROOT/shared/devices.json" "$ROOT/shared/engines.json" \
   "$ROOT/shared/runtime/pwasim-runtime.js" "$ROOT/shared/runtime/pwasim-apis.js" "$APP/Contents/Resources/"
mkdir -p "$APP/Contents/Resources/testpage"
cp "$ROOT/testpage/"* "$APP/Contents/Resources/testpage/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>PWASim</string>
  <key>CFBundleDisplayName</key><string>PWASim</string>
  <key>CFBundleIdentifier</key><string>app.pwasim.mac</string>
  <key>CFBundleExecutable</key><string>PWASim</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsArbitraryLoadsInWebContent</key><true/><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
PLIST
# Ad-hoc signature WITHOUT the hardened runtime: the hardened runtime would strip the
# DYLD_FRAMEWORK_PATH that loads a downloaded WebKit engine (see docs/engines.md).
codesign --force --sign - "$APP"
echo "Built $APP"
if [[ "${1:-}" == "--run" ]]; then open "$APP"; fi
