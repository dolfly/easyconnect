#!/usr/bin/env bash
# CI 入口：登录由 workflow 完成，这里只负责全矩阵构建推送
set -euo pipefail

cd "$(dirname "$0")/.."
export PUSH=1
exec ./scripts/build-all.sh
