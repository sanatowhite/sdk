#!/usr/bin/env bash
#
# run-demo.sh — build the demo app, install it on a simulator, screenshot every tab, and gate on
# the capability matrix.
#
#   ./demo/ios/run-demo.sh                      # iPhone 17 (iOS 27), all four tabs
#   ./demo/ios/run-demo.sh --tab capabilities   # only one tab
#   ./demo/ios/run-demo.sh --device "iPhone Air" --out /tmp/shots
#
# Why this exists: an SPM executable target produces a bare Mach-O binary, not an `.app` bundle,
# so `simctl install` cannot take it directly. Wrapping it in a minimal bundle here is what makes
# "run the SDK on a simulator" a one-liner — and the screenshots are the only evidence that the
# SwiftUI surface actually renders (unit tests never touch layout).
#
# The exit code is the matrix's, not the screenshot loop's: the app writes
# `Documents/capability-matrix.json`, this script prints `id | module | status | detail` from it and
# fails when any row is FAIL. That is what makes "demo coverage == module list" checkable in CI.
set -euo pipefail

cd "$(dirname "$0")"

DEVICE="iPhone 17"
TABS=(capabilities components screens diagnostics)
OUT="${TMPDIR:-/tmp}/sanato-demo-shots"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --device) DEVICE="$2"; shift 2 ;;
    --tab) TABS=("$2"); shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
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

xcrun simctl uninstall "$UDID" io.sanato.demo >/dev/null 2>&1 || true
xcrun simctl install "$UDID" "$APP_DIR"

# ── Evidence for the tool row ────────────────────────────────────────────────────────────────────
# `LogKitDecrypt` is an executable target, so the app cannot run it. Rather than let that row say
# "skipped" with nothing behind it, build the CLI, run it on the host against the shared golden
# fixture, and drop both the binary and its transcript into the app's Documents.
DATA_DIR="$(xcrun simctl get_app_container "$UDID" io.sanato.demo data)"
mkdir -p "$DATA_DIR/Documents"
SDK_ROOT="$(cd ../.. && pwd)"
if (cd "$SDK_ROOT" && swift build --product logkit-decrypt >/dev/null 2>&1); then
  CLI_BIN="$(cd "$SDK_ROOT" && swift build --product logkit-decrypt --show-bin-path)/logkit-decrypt"
  if [[ -x "$CLI_BIN" ]]; then
    cp "$CLI_BIN" "$DATA_DIR/Documents/logkit-decrypt"
    EVIDENCE="$DATA_DIR/Documents/logkit-decrypt-evidence.txt"
    {
      echo "\$ logkit-decrypt --private-key logkit/fixtures/golden-p256-private-key.pem --in logkit/fixtures/android-written-lkf1.logkit --verify-seq"
      "$CLI_BIN" --private-key "$SDK_ROOT/logkit/fixtures/golden-p256-private-key.pem" \
        --in "$SDK_ROOT/logkit/fixtures/android-written-lkf1.logkit" --verify-seq 2>&1 || true
      echo "exit=$?"
    } > "$EVIDENCE"
    echo "==> logkit-decrypt evidence: $(wc -l < "$EVIDENCE" | tr -d ' ') lines"
  fi
else
  echo "==> warning: could not build logkit-decrypt; the tool row will report no binary" >&2
fi

MATRIX_JSON="$DATA_DIR/Documents/capability-matrix.json"

# ── Launch, wait for the matrix, screenshot ─────────────────────────────────────────────────────
mkdir -p "$OUT"

launch() {
  local tab="$1" matrix="$2"
  xcrun simctl terminate "$UDID" io.sanato.demo >/dev/null 2>&1 || true
  xcrun simctl launch "$UDID" io.sanato.demo -demoTab "$tab" -demoMatrix "$matrix" >/dev/null
}

wait_for_matrix() {
  # The matrix includes a trickling 1 MiB download and a real Retry-After wait, so this is a slow
  # poll with a generous ceiling — not a fixed sleep that silently screenshots a half-filled table.
  for _ in $(seq 1 120); do
    if [[ -f "$MATRIX_JSON" ]]; then
      if python3 - "$MATRIX_JSON" >/dev/null 2>&1 <<'PY'
import json, sys
try:
    doc = json.load(open(sys.argv[1]))
except Exception:
    raise SystemExit(1)
rows = doc.get("rows") or []
raise SystemExit(0 if rows and all(r.get("status") for r in rows) else 1)
PY
      then
        return 0
      fi
    fi
    sleep 1
  done
  return 1
}

first=1
for tab in "${TABS[@]}"; do
  if [[ "$first" == "1" ]]; then
    echo "==> launching on $tab (running the matrix)"
    launch "$tab" yes
    if ! wait_for_matrix; then
      echo "error: the app never wrote a complete $MATRIX_JSON" >&2
      exit 1
    fi
    first=0
  else
    echo "==> launching on $tab"
    launch "$tab" no
  fi
  sleep 3
  xcrun simctl io "$UDID" screenshot "$OUT/$tab.png" >/dev/null 2>&1
  echo "==> $OUT/$tab.png"
done

# ── The matrix table + the exit code ────────────────────────────────────────────────────────────
if [[ ! -f "$MATRIX_JSON" ]]; then
  echo "error: no capability matrix at $MATRIX_JSON" >&2
  exit 1
fi

python3 - "$MATRIX_JSON" <<'PY'
import json, sys

doc = json.load(open(sys.argv[1]))
rows = doc["rows"]
widths = {key: max(len(str(row[key])) for row in rows) for key in ("id", "module", "status")}
header = f"{'id':<{widths['id']}}  {'module':<{widths['module']}}  {'status':<{widths['status']}}  detail"
print()
print(f"platform={doc.get('platform')}  generatedAt={doc.get('generatedAt')}  rows={len(rows)}")
print(header)
print("-" * len(header))
for row in rows:
    print(f"{row['id']:<{widths['id']}}  {row['module']:<{widths['module']}}  "
          f"{row['status']:<{widths['status']}}  {row['detail']}")

fails = [row for row in rows if row["status"] == "FAIL"]
skips = [row for row in rows if row["status"] == "SKIPPED"]
unknown = [row for row in rows if row["status"] not in ("PASS", "FAIL", "SKIPPED")]
print()
print(f"PASS {len(rows) - len(fails) - len(skips)} · FAIL {len(fails)} · SKIPPED {len(skips)}")
for row in skips:
    print(f"  skipped: {row['id']} — {row['detail']}")
if unknown:
    print(f"error: {len(unknown)} row(s) used a status outside PASS/FAIL/SKIPPED: "
          f"{[row['id'] for row in unknown]}", file=sys.stderr)
    raise SystemExit(1)
if fails:
    print(f"error: {len(fails)} matrix row(s) FAILED: {[row['id'] for row in fails]}", file=sys.stderr)
    raise SystemExit(1)
PY

echo "==> done ($DEVICE, $UDID)"
