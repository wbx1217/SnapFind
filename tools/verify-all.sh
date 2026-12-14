#!/usr/bin/env bash
# 四合一全量验收脚本：Rust 单测 + Rust lib 零警告检查 + domain-guard + HarmonyOS HAP 编译。
# 用法：
#   bash tools/verify-all.sh           # 日常验收（不重编 .so，秒级）
#   bash tools/verify-all.sh --native  # 改了 native/src/ 时先交叉编译 arm64/x86_64 .so
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT"

BUILD_NATIVE=0
for arg in "$@"; do
  case "$arg" in
    --native) BUILD_NATIVE=1 ;;
    *) echo "Unknown arg: $arg (supported: --native)" >&2; exit 2 ;;
  esac
done

# 1. 自动定位 DevEco Studio 工具链（支持环境变量覆盖）
DEVECO_ROOT="${DEVECO_ROOT:-/d/Program Files/Huawei/DevEco Studio}"
export DEVECO_SDK_HOME="${DEVECO_SDK_HOME:-$DEVECO_ROOT/sdk}"
NODE_BIN="${NODE_BIN:-$(command -v node || echo "$DEVECO_ROOT/tools/node/node.exe")}"
DEVECO_NODE="$DEVECO_ROOT/tools/node/node.exe"
HVIGORW_JS="$DEVECO_ROOT/tools/hvigor/bin/hvigorw.js"
JBR_BIN="$DEVECO_ROOT/jbr/bin"

if [ -d "$JBR_BIN" ]; then
  export PATH="$JBR_BIN:$PATH"
fi

echo "=== [1/4] Rust unit tests ==="
cargo test --manifest-path "$PROJECT_ROOT/native/Cargo.toml"

echo "=== [2/4] Rust lib check ==="
cargo check --manifest-path "$PROJECT_ROOT/native/Cargo.toml" --lib

if [ "$BUILD_NATIVE" -eq 1 ]; then
  echo "=== [2.5/4] OHOS native cross-compile (arm64 + x86_64) ==="
  bash "$PROJECT_ROOT/native/build-ohos.sh"
fi

echo "=== [3/4] ArkTS domain-guard ==="
"$NODE_BIN" "$PROJECT_ROOT/tools/domain-guard/run.mjs"

echo "=== [4/4] HarmonyOS HAP build (hvigorw assembleHap) ==="
if [ ! -f "$DEVECO_NODE" ] || [ ! -f "$HVIGORW_JS" ]; then
  echo "ERROR: DevEco Studio node/hvigorw not found under $DEVECO_ROOT (set DEVECO_ROOT)" >&2
  exit 1
fi
# Windows 路径转换给 DevEco node/hvigorw
if command -v cygpath >/dev/null 2>&1; then
  export DEVECO_SDK_HOME="$(cygpath -w "$DEVECO_SDK_HOME")"
  HVIGORW_WIN="$(cygpath -w "$HVIGORW_JS")"
else
  HVIGORW_WIN="$HVIGORW_JS"
fi
"$DEVECO_NODE" "$HVIGORW_WIN" assembleHap --no-daemon

echo "ALL VERIFICATION GATES PASSED."
