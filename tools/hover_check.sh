#!/usr/bin/env bash
# 悬停实测：把指针依次放到第 1/2/3 条结果行，各截一张图。
# 目的：确认「悬停切换跟手」以及「悬停底只覆盖该行、分割线不被切断」。
set -u

HDC="/d/Program Files/Huawei/DevEco Studio/sdk/default/openharmony/toolchains/hdc.exe"
OUT=".tmp"
REMOTE="/data/local/tmp"
export MSYS_NO_PATHCONV=1

X=1560
ROWS=(742 857 972)

mkdir -p "$OUT"

for i in "${!ROWS[@]}"; do
  Y=${ROWS[$i]}
  echo "===== hover row$i at $X,$Y ====="
  # uinput 是 2in1 上最直接的指针注入；失败再退回 uitest
  "$HDC" shell uinput -M -m "$X" "$Y" >/dev/null 2>&1 \
    || "$HDC" shell uitest uiInput mouseMove "$X" "$Y" >/dev/null 2>&1
  sleep 0.6
  "$HDC" shell snapshot_display -f "$REMOTE/h$i.jpeg" >/dev/null 2>&1
  "$HDC" file recv "$REMOTE/h$i.jpeg" "$OUT/h$i.jpeg" >/dev/null 2>&1
done

echo "===== outputs ====="
ls -l "$OUT"/h0.jpeg "$OUT"/h1.jpeg "$OUT"/h2.jpeg 2>&1
