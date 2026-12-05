#!/usr/bin/env bash
# 一次性验证：覆盖安装 -> 冷启动 -> 截图 -> 导出布局
# 目的：把所有设备侧动作收进一次调用，只开一个终端窗口。
set -u

HDC="/d/Program Files/Huawei/DevEco Studio/sdk/default/openharmony/toolchains/hdc.exe"
# 注意：hdc.exe 是 Windows 程序，传 "D:/..." 会被当成相对路径再拼一次 cwd，
# 所以本机侧一律用相对路径（脚本必须在工程根目录执行）。
HAP="entry/build/default/outputs/default/entry-default-signed.hap"
BUNDLE="com.example.filesearch_ohos"
ABILITY="EntryAbility"
OUT=".tmp"
REMOTE="/data/local/tmp"

export MSYS_NO_PATHCONV=1
mkdir -p "$OUT"

step() { echo "===== $1 ====="; }

step "targets"
"$HDC" list targets

step "install (覆盖安装，不 uninstall)"
"$HDC" app install -r "$HAP" || { echo "INSTALL FAILED"; exit 1; }

step "cold start"
"$HDC" shell aa force-stop "$BUNDLE" >/dev/null 2>&1
sleep 1
"$HDC" shell aa start -a "$ABILITY" -b "$BUNDLE"
# 冷启动要等约 6s，4s 时还停在启动屏（白底 + 图标），截图会误判成界面空白。
sleep 7

step "screenshot"
"$HDC" shell snapshot_display -f "$REMOTE/v1.jpeg"
"$HDC" file recv "$REMOTE/v1.jpeg" "$OUT/v1.jpeg"

step "dump layout"
"$HDC" shell uitest dumpLayout -p "$REMOTE/v1.json" >/dev/null 2>&1
"$HDC" file recv "$REMOTE/v1.json" "$OUT/v1.json"

step "result"
ls -l "$OUT/v1.jpeg" "$OUT/v1.json" 2>&1
echo "DONE"
