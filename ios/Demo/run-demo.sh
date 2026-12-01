#!/usr/bin/env bash
#
# run-demo.sh — build the demo app, install it on a simulator and screenshot every tab.
#
#   ./Demo/run-demo.sh                      # iPhone 17 (iOS 27), all tabs
#   ./Demo/run-demo.sh --tab runs           # only one tab
#   ./Demo/run-demo.sh --device "iPhone Air" --out /tmp/shots
#
# Why this exists: an SPM executable target produces a bare Mach-O binary, not an `.app` bundle,
# so `simctl install` cannot take it directly. Wrapping it in a minimal bundle here is what makes
# "run the SDK on a simulator" a one-liner instead of a documented ritual — and the screenshots are
# the only evidence that the SwiftUI surface actually renders (unit tests never touch layout).
set -euo pipefail

cd "$(dirname "$0")"

DEVICE="iPhone 17"
TABS=(coreUI settings auth runs)
OUT="${TMPDIR:-/tmp}/sanato-demo-shots"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --device) DEVICE="$2"; shift 2 ;;
    --tab) TABS=("$2"); shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown argument $1" >&2; exit 1 ;;
  esac
done

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  for candidate in /Applications/Xcode*.app/Contents/Developer; do
    [[ -d "$candidate" ]] && { export DEVELOPER_DIR="$candidate"; break; }
  done
fi
[[ -n "${DEVELOPER_DIR:-}" ]] || { echo "error: no Xcode found; set DEVELOPER_DIR" >&2; exit 1; }

BUILD_DIR="${TMPDIR:-/tmp}/sanato-demo-build"
echo "==> building (Debug-iphonesimulator)"
xcodebuild -scheme SanatoDemo -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$BUILD_DIR" build >/dev/null

BINARY="$BUILD_DIR/Build/Products/Debug-iphonesimulator/SanatoDemo"
[[ -f "$BINARY" ]] || { echo "error: expected binary at $BINARY" >&2; exit 1; }

# Minimal .app around the bare executable. iOS refuses to launch a bundle without a CFBundleExecutable
# matching a real file, so this is not optional padding.
APP_DIR="${TMPDIR:-/tmp}/sanato-demo-app/SanatoDemo.app"
rm -rf "${APP_DIR%/*}"
mkdir -p "$APP_DIR"
cp "$BINARY" "$APP_DIR/SanatoDemo"
cat > "$APP_DIR/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>SanatoDemo</string>
  <key>CFBundleIdentifier</key><string>io.sanato.demo</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>SanatoDemo</string>
  <key>CFBundleDisplayName</key><string>Sanato Demo</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>MinimumOSVersion</key><string>27.0</string>
  <key>LSRequiresIPhoneOS</key><true/>
  <key>UILaunchScreen</key><dict/>
  <key>UISupportedInterfaceOrientations</key>
  <array><string>UIInterfaceOrientationPortrait</string></array>
</dict>
</plist>
PLIST

echo "==> booting $DEVICE"
UDID="$(xcrun simctl list devices available | grep -E "^[[:space:]]+$DEVICE \(" | head -1 | sed -E 's/.*\(([0-9A-Fa-f-]{36})\).*/\1/')"
[[ -n "$UDID" ]] || { echo "error: simulator '$DEVICE' not found (xcrun simctl list devices available)" >&2; exit 1; }
xcrun simctl boot "$UDID" >/dev/null 2>&1 || true
xcrun simctl bootstatus "$UDID" -b >/dev/null

xcrun simctl install "$UDID" "$APP_DIR"
mkdir -p "$OUT"

for tab in "${TABS[@]}"; do
  xcrun simctl terminate "$UDID" io.sanato.demo >/dev/null 2>&1 || true
  xcrun simctl launch "$UDID" io.sanato.demo -demoTab "$tab" >/dev/null
  # The Runs tab performs real work (logkit flush + export) on appear; give it room.
  sleep 6
  xcrun simctl io "$UDID" screenshot "$OUT/$tab.png" >/dev/null 2>&1
  echo "==> $OUT/$tab.png"
done

echo "==> done ($DEVICE, $UDID)"
