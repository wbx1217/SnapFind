#!/usr/bin/env bash
# SnapFind 全量验收门禁（bash 入口；逻辑在 tools/verify-all.mjs，Node 实现）。
#
# 门禁顺序：
#   1) cargo test（Rust 单测）
#   2) cargo check --lib（项目 crate 的 warning 硬失败；依赖 warning 不阻塞）
#   3) [--native] 交叉编译 arm64-v8a + x86_64 .so，安装到 entry/libs/ 并核对 N-API 契约
#   4) .so 新鲜度：两个 ABI 的 mtime 必须不早于 native/src/**/*.rs（及 Cargo.toml/lock/build.rs）
#   5) ArkTS domain-guard（domain 纯净性/注册完整性 + 纯逻辑单测）
#   6) N-API 静态契约检查（Rust ↔ entry index.d.ts ↔ native/dist/index.d.ts ↔ SearchEngineBridge）
#   7) hvigorw assembleHap（DevEco Studio）
#
# 用法：
#   bash tools/verify-all.sh           # 日常验收（不重编 .so；改了 Rust 后新鲜度检查会硬失败）
#   bash tools/verify-all.sh --native  # 改了 native/src/ 时先重编两个 ABI 的 .so
#
# Windows 上若 Git Bash 本身报 "couldn't create signal pipe"（sandbox/管道问题），
# 可直接用 Node 运行同一套门禁：node tools/verify-all.mjs [--native]。
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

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

exec "$NODE_BIN" "$PROJECT_ROOT/tools/verify-all.mjs" "$@"
