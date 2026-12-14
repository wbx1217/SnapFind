#!/usr/bin/env bash
# 构建 Rust NAPI 引擎并把产物安装到鸿蒙工程的 libs 目录。
# 用法：在 native/ 目录下执行 bash build-ohos.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST_DIR="$SCRIPT_DIR/dist"

# ---- 自动探测 OHOS_NDK_HOME（DevEco Studio 自带 SDK）----
# ohrs 需要 OHOS_NDK_HOME 指向 <sdk>/default/openharmony，内部会拼 native/llvm 与同级 hms。
# 若已手动设置则沿用；否则按常见安装位置依次探测。
if [ -z "${OHOS_NDK_HOME:-}" ]; then
  for candidate in \
    "/d/Program Files/Huawei/DevEco Studio/sdk/default/openharmony" \
    "/c/Program Files/Huawei/DevEco Studio/sdk/default/openharmony" \
    "$HOME/AppData/Local/Huawei/Sdk/default/openharmony"; do
    if [ -d "$candidate/native/llvm" ]; then
      export OHOS_NDK_HOME="$candidate"
      break
    fi
  done
fi

if [ -z "${OHOS_NDK_HOME:-}" ] || [ ! -d "$OHOS_NDK_HOME/native/llvm" ]; then
  echo "ERROR: 未找到鸿蒙 native 工具链。请在 DevEco Studio 中安装 Native SDK，" >&2
  echo "       或手动设置 OHOS_NDK_HOME 指向 <sdk>/default/openharmony。" >&2
  exit 1
fi
echo "OHOS_NDK_HOME=$OHOS_NDK_HOME"

echo "[1/3] ohrs build (arm64 + x86_64, release)"
cd "$SCRIPT_DIR"
# ohrs 的 -a 按单次 arch 处理更稳妥，分两次调用确保两个产物都生成
ohrs build --release -a arm64 --dist "$DIST_DIR"
ohrs build --release -a x86_64 --dist "$DIST_DIR"

echo "[2/3] 安装 .so 到 entry/libs/"
install_so() {
  local src="$1"
  local dst="$2"
  if [ -f "$src" ]; then
    cp -f "$src" "$dst"
    echo "  installed: $dst"
  else
    echo "  WARN missing: $src" >&2
  fi
}

# 注意：ohrs 产物目录名是 arm64-v8a（不是 arm64）
install_so "$DIST_DIR/arm64-v8a/libfilesearch.so" "$PROJECT_ROOT/entry/libs/arm64-v8a/libfilesearch.so"
install_so "$DIST_DIR/x86_64/libfilesearch.so" "$PROJECT_ROOT/entry/libs/x86_64/libfilesearch.so"

echo "[3/3] 校验 index.d.ts"
# 类型声明由手工维护（entry/src/main/cpp/types/libfilesearch/index.d.ts）：
# 使用 SearchHit/EngineStatus 等短名，并修正 ohrs 生成版对 u64 的映射（size 走字符串）。
# ohrs 生成版存于 dist/index.d.ts，仅作 ABI 签名核对参考，不自动覆盖。
DTS="$PROJECT_ROOT/entry/src/main/cpp/types/libfilesearch/index.d.ts"
if [ -f "$DIST_DIR/index.d.ts" ] && [ -f "$DTS" ]; then
  for fn in initEngine updateScanRoots search searchAsync refreshDir recordVisit setFrecencyEnabled clearFrecency getStatus listSubdirs computeTreemap; do
    if ! grep -q "$fn" "$DTS"; then
      echo "  WARN: index.d.ts 缺少导出函数 $fn，请对照 dist/index.d.ts 补全" >&2
    fi
  done
  echo "  checked exports against dist/index.d.ts"
fi

echo "done."
