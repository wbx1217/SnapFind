#!/usr/bin/env bash
# 构建 Rust N-API 引擎并把 arm64-v8a + x86_64 产物安装到 entry/libs/。
#
# 用法：在 native/ 目录下执行 `bash build-ohos.sh`（或 `bash native/build-ohos.sh`）。
# 实际构建/安装/契约校验逻辑在 `tools/native-build.mjs`（Node 实现）：
#   - ohrs build 两个 ABI，任一缺失/为空即失败；
#   - 安装后校验产物存在、非空、与 native/dist 内容一致，缺失不再只是 WARN；
#   - 最后运行 tools/contract-check.mjs，核对 Rust ↔ entry index.d.ts ↔ native/dist/index.d.ts ↔ bridge；
#   - 不依赖 Git Bash 的 cp/grep/管道，Windows 下可直接 `node tools/native-build.mjs`。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

NODE_BIN="${NODE_BIN:-}"
if [ -z "$NODE_BIN" ]; then
  if command -v node >/dev/null 2>&1; then
    NODE_BIN="$(command -v node)"
  else
    for candidate in \
      "/d/Program Files/Huawei/DevEco Studio/tools/node/node.exe" \
      "/c/Program Files/Huawei/DevEco Studio/tools/node/node.exe" \
      "$HOME/AppData/Local/Huawei/Sdk/tools/node/node.exe"; do
      if [ -x "$candidate" ]; then
        NODE_BIN="$candidate"
        break
      fi
    done
  fi
fi

if [ -z "$NODE_BIN" ] || { ! command -v "$NODE_BIN" >/dev/null 2>&1 && [ ! -x "$NODE_BIN" ]; }; then
  echo "ERROR: 找不到 Node.js（需要 >= 22.18 或 >= 23.6，已验证 v24.14.0）。请设置 NODE_BIN。" >&2
  exit 1
fi

exec "$NODE_BIN" "$PROJECT_ROOT/tools/native-build.mjs" "$@"
