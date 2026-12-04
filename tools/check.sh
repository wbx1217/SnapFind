#!/usr/bin/env bash
# domain 层自测：不需要模拟器，秒级返回。
# 改了 domain/ 或 common/util、common/constants 下的任何逻辑，先跑这个。
set -euo pipefail

cd "$(dirname "$0")/.."

NODE="${NODE_BIN:-node}"
if ! command -v "$NODE" >/dev/null 2>&1; then
  NODE="/d/Program Files/Huawei/DevEco Studio/tools/node/node.exe"
fi

if [ ! -x "$NODE" ] && ! command -v "$NODE" >/dev/null 2>&1; then
  echo "找不到 node，请设置 NODE_BIN 指向可执行文件" >&2
  exit 1
fi

"$NODE" tools/domain-guard/run.mjs
