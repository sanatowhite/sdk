#!/usr/bin/env bash
#
# 薄转发壳。真正的脚本是 android/scripts/bootstrap.sh（Android 构建整棵树都在 android/，
# 版本号文件 version.properties 在最外层）。
#
# 保留这个入口是因为 TEMPLATE.md / README.md / 外部文档一直写 `./scripts/bootstrap.sh`——
# 转发比改所有引用安全（尤其是已经 fork 出去的副本）。
#
# Usage:
#   ./scripts/bootstrap.sh com.yourcompany.yourapp "Your App Name"
set -euo pipefail

exec "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/android/scripts/bootstrap.sh" "$@"
