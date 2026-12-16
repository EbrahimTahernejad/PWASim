#!/usr/bin/env bash
# Build PWASim.app (release) into build/. Usage: scripts/build-macos.sh [--run]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/PWASim.app"
cd "$ROOT/macos"
swift build -c release
BIN="$(swift build -c release --show-bin-path)/PWASim"
# Swift-only WebKit symbols are missing from older engine builds; dyld would refuse to start the app on them.
if nm -u "$BIN" | grep -E '^_\$s.*6WebKit'; then
  echo "error: the app links the Swift-only WebKit symbols above; use the Objective-C API (see AsyncScript in AgentTools.swift)" >&2; exit 1
fi
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/PWASim"
cp "$ROOT/shared/devices.json" "$ROOT/shared/engines.json" "$ROOT/shared/mcp-tools.json" "$ROOT/shared/agent-guides.json" \
   "$ROOT/shared/runtime/pwasim-runtime.js" "$ROOT/shared/runtime/pwasim-apis.js" "$ROOT/shared/runtime/pwasim-agent.js" "$APP/Contents/Resources/"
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
  <key>CFBundleShortVersionString</key><string>0.2.0</string>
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
