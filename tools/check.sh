#!/usr/bin/env bash
# domain 层自测：不需要模拟器，秒级返回。
# 改了 domain/ 或 common/util、common/constants 下的任何逻辑，先跑这个。
#
# 需要 Node.js >= 22.18 或 >= 23.6（已验证 v24.14.0；22.6–22.17 需 --experimental-strip-types）。
# 也可以直接运行：node tools/domain-guard/run.mjs
# 完整门禁（Rust 单测 / cargo check 零 warning / .so 新鲜度 / 契约检查 / HAP）请用：
#   node tools/verify-all.mjs [--native]
set -euo pipefail

cd "$(dirname "$0")/.."

NODE="${NODE_BIN:-node}"
if ! command -v "$NODE" >/dev/null 2>&1; then
  for candidate in \
    "/d/Program Files/Huawei/DevEco Studio/tools/node/node.exe" \
    "/c/Program Files/Huawei/DevEco Studio/tools/node/node.exe" \
    "$HOME/AppData/Local/Huawei/Sdk/tools/node/node.exe"; do
    if [ -x "$candidate" ]; then
      NODE="$candidate"
      break
    fi
  done
fi

if ! command -v "$NODE" >/dev/null 2>&1 && [ ! -x "$NODE" ]; then
  echo "找不到 node（需要 >= 22.18 或 >= 23.6，已验证 v24.14.0），请设置 NODE_BIN 指向可执行文件" >&2
  exit 1
fi

"$NODE" tools/domain-guard/run.mjs
