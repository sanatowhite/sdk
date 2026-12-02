#!/usr/bin/env bash
#
# build-test.sh — one command that runs every iOS-side gate.
#
#   ./tools/build-test.sh
#
# Gates, in order (each must pass):
#   1. swift build        — every library target compiles for the host (macOS) toolchain
#   2. swift test         — every module's XCTest target passes
#   3. check-module-graph — the 4-tier target graph has no illegal edge
#
# The DEVELOPER_DIR dance below is not cosmetic. `XCTest` ships with Xcode, not with Command Line
# Tools, so on a machine where `xcode-select -p` points at `/Library/Developer/CommandLineTools`,
# `swift test` fails with "unable to resolve module dependency: 'XCTest'" — even though `swift build`
# works fine. If an Xcode is installed but not selected, this script selects it for the duration of
# the run without touching the machine's global `xcode-select` setting.
set -euo pipefail

cd "$(dirname "$0")/.."

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  selected="$(xcode-select -p 2>/dev/null || true)"
  if [[ -z "$selected" || ! -d "$selected/Platforms/MacOSX.platform/Developer/Library/Frameworks/XCTest.framework" ]]; then
    for candidate in /Applications/Xcode*.app/Contents/Developer; do
      if [[ -d "$candidate/Platforms/MacOSX.platform/Developer/Library/Frameworks/XCTest.framework" ]]; then
        export DEVELOPER_DIR="$candidate"
        echo "note: using $candidate for XCTest (the selected toolchain is $( [[ -n "$selected" ]] && echo "$selected" || echo '<none>' ))"
        break
      fi
    done
  fi
fi

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  installed="$(xcode-select -p 2>/dev/null || true)"
  if [[ ! -d "$installed/Platforms/MacOSX.platform/Developer/Library/Frameworks/XCTest.framework" ]]; then
    echo "error: XCTest is not available from the selected toolchain ($installed)." >&2
    echo "       Install Xcode, or run: DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer $0" >&2
    exit 1
  fi
fi

echo "==> swift build"
swift build

echo "==> swift test"
swift test

echo "==> module graph"
swift tools/check-module-graph.swift

echo "==> all gates passed"
