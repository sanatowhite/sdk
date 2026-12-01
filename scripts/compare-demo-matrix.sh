#!/usr/bin/env bash
#
# compare-demo-matrix.sh — diff the iOS and Android capability-matrix.json files.
#
#   scripts/compare-demo-matrix.sh ios-capability-matrix.json android-capability-matrix.json
#
# The two demos write the same schema on purpose (`platform`, `generatedAt`, `rows` with
# `id`/`module`/`androidModule`/`status`/`detail`), so "how far apart are the two demos" is a
# one-command answer instead of a hand-diff:
#
#   * rows present on one side only        → a module that demo does not exercise at all
#   * rows whose status differs            → PASS/FAIL/SKIPPED drift
#   * rows whose module mapping disagrees  → the id no longer points at the same module
#
# Exit code is 0 only when the two files agree row for row. Any difference is reported on stdout
# and exits 1, so this can gate a CI job that has both artifacts.
set -euo pipefail

usage() {
  echo "usage: $(basename "$0") <ios-matrix.json> <android-matrix.json>" >&2
  exit 2
}

[[ $# -eq 2 ]] || usage
[[ -f "$1" ]] || { echo "error: no such file: $1" >&2; exit 2; }
[[ -f "$2" ]] || { echo "error: no such file: $2" >&2; exit 2; }

python3 - "$1" "$2" <<'PY'
import json
import sys

left_path, right_path = sys.argv[1], sys.argv[2]


def load(path):
    with open(path, encoding="utf-8") as handle:
        document = json.load(handle)
    rows = document.get("rows")
    if not isinstance(rows, list):
        raise SystemExit(f"error: {path} has no rows[] — is it a capability-matrix.json?")
    return document, {row["id"]: row for row in rows}


left_doc, left = load(left_path)
right_doc, right = load(right_path)
left_name = left_doc.get("platform", "left")
right_name = right_doc.get("platform", "right")

only_left = [row_id for row_id in left if row_id not in right]
only_right = [row_id for row_id in right if row_id not in left]
shared = [row_id for row_id in left if row_id in right]

status_drift = [
    (row_id, left[row_id]["status"], right[row_id]["status"])
    for row_id in shared
    if left[row_id]["status"] != right[row_id]["status"]
]

# The id is the contract; `androidModule` on the iOS side must name the Android module the other
# side's row actually exercises. A mismatch means the mapping table drifted, not that a check broke.
mapping_drift = [
    (row_id, left[row_id].get("androidModule"), right[row_id].get("module"))
    for row_id in shared
    if left[row_id].get("androidModule", "").lstrip(":") != right[row_id].get("module", "").lstrip(":")
]

print(f"{left_name}: {left_path}  ({len(left)} rows)")
print(f"{right_name}: {right_path}  ({len(right)} rows)")
print()

if not (only_left or only_right or status_drift or mapping_drift):
    print(f"identical: {len(shared)} rows, same status and module mapping on both sides.")
    raise SystemExit(0)

if only_left:
    print(f"only in {left_name} ({len(only_left)}):")
    for row_id in only_left:
        print(f"  - {row_id}  [{left[row_id]['status']}]  {left[row_id].get('detail', '')[:70]}")
    print()

if only_right:
    print(f"only in {right_name} ({len(only_right)}):")
    for row_id in only_right:
        print(f"  - {row_id}  [{right[row_id]['status']}]  {right[row_id].get('detail', '')[:70]}")
    print()

if status_drift:
    print(f"status differs ({len(status_drift)}):")
    for row_id, left_status, right_status in status_drift:
        print(f"  {row_id:<24} {left_name}={left_status:<8} {right_name}={right_status}")
        print(f"  {'':<24} {left_name}: {left[row_id].get('detail', '')[:80]}")
        print(f"  {'':<24} {right_name}: {right[row_id].get('detail', '')[:80]}")
    print()

if mapping_drift:
    print(f"module mapping differs ({len(mapping_drift)}):")
    for row_id, left_module, right_module in mapping_drift:
        print(f"  {row_id:<24} {left_name}.androidModule={left_module}  {right_name}.module={right_module}")
    print()

raise SystemExit(1)
PY
