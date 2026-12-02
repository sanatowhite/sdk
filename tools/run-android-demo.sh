#!/usr/bin/env bash
#
# run-android-demo.sh — build the four-tab demo, install it on a running emulator/device, drive every
# tab, screenshot each one, pull capability-matrix.json and gate on it.
#
#   ./tools/run-android-demo.sh                        # every tab, first ready device
#   ./tools/run-android-demo.sh --tab capabilities     # only one tab
#   ./tools/run-android-demo.sh --serial emulator-5554 --out /tmp/shots
#
# This is the Android counterpart of demo/ios/run-demo.sh and answers the same question with the
# same artifact: the app writes `<external files>/capability-matrix.json`, this script prints
# `id | module | status | detail` from it and exits non-zero when any row is FAIL. `tools/
# compare-demo-matrix.sh ios.json android.json` is what turns that into a cross-platform answer.
#
# Tab selection is an intent extra (`--es demoTab <name>`, plus `--ez demoRunAll true`), which is
# the Android equivalent of the iOS `-demoTab` / `-demoMatrix` launch arguments. `MainActivity` is
# `singleTop`, so re-launching with a different `demoTab` switches tabs *inside the running
# process* — that is what keeps the "this screen rendered" flags alive across the tab tour.
set -euo pipefail

cd "$(dirname "$0")/.."   # → 仓库根，gradlew 和 :app 都在这一层

PKG="io.sanato.apptemplate.debug"
ACTIVITY="$PKG/io.sanato.apptemplate.MainActivity"
APK="app/android/build/outputs/apk/debug/app-debug.apk"
TABS=(capabilities components screens diagnostics)
OUT="${TMPDIR:-/tmp}/sanato-android-demo-shots"
SERIAL="${ANDROID_SERIAL:-}"
SKIP_BUILD=0
SETTLE_SECONDS=3

while [[ $# -gt 0 ]]; do
  case "$1" in
    --serial) SERIAL="$2"; shift 2 ;;
    --tab) TABS=("$2"); shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --settle) SETTLE_SECONDS="$2"; shift 2 ;;
    --skip-build) SKIP_BUILD=1; shift ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    *) echo "unknown argument $1" >&2; exit 1 ;;
  esac
done

# ── adb on PATH, or from the SDK this machine actually has ────────────────────────────────────────
if ! command -v adb >/dev/null 2>&1; then
  for candidate in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" "$HOME/Library/Android/sdk"; do
    if [[ -n "$candidate" && -x "$candidate/platform-tools/adb" ]]; then
      export PATH="$candidate/platform-tools:$PATH"
      break
    fi
  done
fi
command -v adb >/dev/null 2>&1 || { echo "error: adb not found; set ANDROID_HOME or put platform-tools on PATH" >&2; exit 1; }

if [[ -z "$SERIAL" ]]; then
  # Prefer an emulator: installing a debug build on someone's phone because it happened to be
  # plugged in is exactly the kind of surprise a demo script should not cause.
  SERIAL="$(adb devices | awk 'NR>1 && $2=="device" && $1 ~ /^emulator-/ {print $1; exit}')"
fi
if [[ -z "$SERIAL" ]]; then
  SERIAL="$(adb devices | awk 'NR>1 && $2=="device" {print $1; exit}')"
fi
[[ -n "$SERIAL" ]] || {
  echo "error: no adb device in state 'device'. Running now:" >&2
  adb devices >&2
  echo "(boot one with: emulator -avd <name> -no-window -gpu swiftshader_indirect)" >&2
  exit 1
}
ADB=(adb -s "$SERIAL")
echo "==> device $SERIAL ($("${ADB[@]}" shell getprop ro.build.version.sdk | tr -d '\r') / $("${ADB[@]}" shell getprop ro.product.model | tr -d '\r'))"

# ── build + install ───────────────────────────────────────────────────────────────────────────────
if [[ "$SKIP_BUILD" == "0" ]]; then
  echo "==> building :app:assembleDebug"
  ./gradlew :app:assembleDebug --console=plain -q
fi
[[ -f "$APK" ]] || { echo "error: no APK at $APK" >&2; exit 1; }

echo "==> installing $APK"
"${ADB[@]}" install -r -t "$APK" >/dev/null

EXTERNAL_JSON="/sdcard/Android/data/$PKG/files/capability-matrix.json"
INTERNAL_JSON="files/capability-matrix.json"

remove_matrix() {
  "${ADB[@]}" shell rm -f "$EXTERNAL_JSON" >/dev/null 2>&1 || true
  "${ADB[@]}" shell run-as "$PKG" rm -f "$INTERNAL_JSON" >/dev/null 2>&1 || true
}

# `adb exec-out cat` instead of `adb pull`: works for both locations and never leaves a partial file.
fetch_matrix() {
  local destination="$1"
  if "${ADB[@]}" exec-out cat "$EXTERNAL_JSON" >"$destination.tmp" 2>/dev/null && [[ -s "$destination.tmp" ]]; then
    mv "$destination.tmp" "$destination"
    return 0
  fi
  if "${ADB[@]}" shell run-as "$PKG" cat "$INTERNAL_JSON" >"$destination.tmp" 2>/dev/null && [[ -s "$destination.tmp" ]]; then
    mv "$destination.tmp" "$destination"
    return 0
  fi
  rm -f "$destination.tmp"
  return 1
}

launch() {
  local tab="$1"
  local run_all="${2:-false}"
  "${ADB[@]}" shell am start -W -n "$ACTIVITY" \
    --es demoTab "$tab" --ez demoRunAll "$run_all" >/dev/null
}

matrix_is_complete() {
  python3 - "$1" >/dev/null 2>&1 <<'PY'
import json, sys
try:
    document = json.load(open(sys.argv[1]))
except Exception:
    raise SystemExit(1)
rows = document.get("rows") or []
raise SystemExit(0 if rows and all(row.get("status") for row in rows) else 1)
PY
}

wait_for_matrix() {
  local destination="$1"
  # The matrix contains a trickled 1 MiB download, two real 5xx retries and a Retry-After wait, so
  # this polls with a generous ceiling instead of sleeping a fixed time and screenshotting a
  # half-filled table.
  for _ in $(seq 1 120); do
    if fetch_matrix "$destination" && matrix_is_complete "$destination"; then
      return 0
    fi
    sleep 1
  done
  return 1
}

# ── Evidence for the tool row ─────────────────────────────────────────────────────────────────────
# `:logkit-decrypt` is a host JVM CLI and cannot run in the app. Build it, run it against the
# committed golden fixture, and push the transcript into the app's external files so the
# `tool-logkit-decrypt` row can report a real exit code instead of a bare "skipped".
EVIDENCE_LOCAL="${TMPDIR:-/tmp}/logkit-decrypt-evidence.txt"
if ./gradlew :logkit-decrypt:installDist --console=plain -q >/dev/null 2>&1; then
  CLI="logkit/android/tools/logkit-decrypt/build/install/logkit-decrypt/bin/logkit-decrypt"
  if [[ -x "$CLI" ]]; then
    {
      echo "\$ logkit-decrypt --private-key logkit/fixtures/golden-p256-private-key.pem \\"
      echo "    --in logkit/fixtures/android-written-lkf1.logkit --verify-seq"
      "$CLI" --private-key logkit/fixtures/golden-p256-private-key.pem \
        --in logkit/fixtures/android-written-lkf1.logkit --verify-seq 2>&1 || true
      echo "exit=$?"
    } >"$EVIDENCE_LOCAL"
    "${ADB[@]}" shell mkdir -p "/sdcard/Android/data/$PKG/files" >/dev/null 2>&1 || true
    "${ADB[@]}" push "$EVIDENCE_LOCAL" "/sdcard/Android/data/$PKG/files/logkit-decrypt-evidence.txt" >/dev/null
    echo "==> logkit-decrypt evidence: $(wc -l <"$EVIDENCE_LOCAL" | tr -d ' ') lines pushed"
  fi
else
  echo "==> warning: :logkit-decrypt:installDist failed; the tool row will report SKIPPED" >&2
fi

# The `log` row decodes what the writer produced, which needs the recipient **private** key. It is
# the repo's throwaway `logkit/android/keys/debug-private-key.pem` (see that directory's README) and it is
# pushed here rather than packaged, so no APK — debug or release — ever contains a private key.
LOG_KEY="logkit/android/keys/debug-private-key.pem"
if [[ -f "$LOG_KEY" ]]; then
  "${ADB[@]}" shell mkdir -p "/sdcard/Android/data/$PKG/files" >/dev/null 2>&1 || true
  "${ADB[@]}" push "$LOG_KEY" "/sdcard/Android/data/$PKG/files/logkit-demo-key.pem" >/dev/null
  echo "==> pushed the logkit demo recipient key ($LOG_KEY)"
else
  echo "==> warning: $LOG_KEY is gone (forked?); the log row will report the wrong-key contract" >&2
fi

# ── Tab tour: screenshot every tab, then run the matrix ───────────────────────────────────────────
mkdir -p "$OUT"
rm -f "$OUT"/*.png 2>/dev/null || true

for tab in "${TABS[@]}"; do
  echo "==> launching on $tab"
  launch "$tab" false
  sleep "$SETTLE_SECONDS"
  "${ADB[@]}" exec-out screencap -p >"$OUT/$tab.png"
  echo "==> $OUT/$tab.png"
done

# Run the matrix last, after every tab has been composed, so the `ui` / `feature-*` rows can report
# `rendered=yes` truthfully. Same process (singleTop) means the flags from the tour are still there.
remove_matrix
echo "==> running all capability probes"
launch "${TABS[${#TABS[@]} - 1]}" true
MATRIX_JSON="${TMPDIR:-/tmp}/android-capability-matrix.json"
if ! wait_for_matrix "$MATRIX_JSON"; then
  echo "error: the app never wrote a complete capability matrix" >&2
  "${ADB[@]}" exec-out screencap -p >"$OUT/failure.png" || true
  exit 1
fi
cp "$MATRIX_JSON" "$OUT/capability-matrix.json"
echo "==> $OUT/capability-matrix.json"

# Back to the matrix tab and re-shoot it: the tour's capabilities shot was taken before the probes
# ran, and the filled-in table is the picture worth keeping.
echo "==> re-shooting capabilities with the finished matrix"
launch capabilities false
sleep "$SETTLE_SECONDS"
"${ADB[@]}" exec-out screencap -p >"$OUT/capabilities.png"
echo "==> $OUT/capabilities.png"

# ── The matrix table + the exit code ─────────────────────────────────────────────────────────────
python3 - "$MATRIX_JSON" <<'PY'
import json, sys

document = json.load(open(sys.argv[1]))
rows = document["rows"]
widths = {key: max(len(str(row[key])) for row in rows) for key in ("id", "module", "status")}
header = f"{'id':<{widths['id']}}  {'module':<{widths['module']}}  {'status':<{widths['status']}}  detail"
print()
print(f"platform={document.get('platform')}  generatedAt={document.get('generatedAt')}  rows={len(rows)}")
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

echo "==> done ($SERIAL)"
