#!/usr/bin/env bash
#
# 薄转发壳。真正的脚本是 android/scripts/run-android-demo.sh（它要 cd 到 android/ 里找
# gradlew 和 :app）。
#
# 保留这个入口是因为 AGENTS.md / CLAUDE.md 当时写的就是 `./run-android-demo.sh`——
# 转发比改所有引用安全。
#
# Usage:
#   ./run-android-demo.sh [--serial emulator-5554] [--tab capabilities] [--out DIR] [--skip-build]
set -euo pipefail

exec "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/android/scripts/run-android-demo.sh" "$@"
