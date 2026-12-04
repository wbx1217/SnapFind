#!/usr/bin/env bash
# 在 2in1 模拟器三个公共目录批量创建测试文件，供文件搜索工具联调。
# 用法：bash native/populate-emulator-files.sh [清空]
# 参数"清空"表示先删除上次创建的测试文件。
set -euo pipefail

export MSYS_NO_PATHCONV=1
HDC="/d/Program Files/Huawei/DevEco Studio/sdk/default/openharmony/toolchains/hdc.exe"
BASE="/storage/media/100/local/files/Docs"

if ! "$HDC" list targets | grep -q .; then
  echo "ERROR: 没有连接的模拟器/设备" >&2
  exit 1
fi

if [ "${1:-}" = "清空" ]; then
  echo "[清理] 删除测试文件"
  "$HDC" shell "rm -f $BASE/Desktop/{2026年度鸿蒙架构方案设计.pdf,项目进度计划_2026Q4.xlsx,产品需求文档_v2.docx,会议记录.txt,UI设计稿.png,演示视频.mp4,主题曲.mp3,源代码备份.zip,main.rs,README.md} 2>/dev/null; rm -f $BASE/Documents/{鸿蒙文件搜索技术方案.pdf,2025年度总结报告.docx,接口API文档.md,数据分析.csv,合同扫描件.pdf,个人简历.pdf} 2>/dev/null; rm -f $BASE/Download/{DevEco\ Studio\ 安装包.exe,rust-1.100.1.tar.gz,测试图片_风景.jpg,安装包.apk,开源许可证.txt} 2>/dev/null" || true
fi

echo "[创建] 桌面"
"$HDC" shell "for f in '2026年度鸿蒙架构方案设计.pdf' '项目进度计划_2026Q4.xlsx' '产品需求文档_v2.docx' '会议记录.txt' 'UI设计稿.png' '演示视频.mp4' '主题曲.mp3' '源代码备份.zip' 'main.rs' 'README.md'; do touch '$BASE/Desktop/\$f'; done"

echo "[创建] 文档"
"$HDC" shell "for f in '鸿蒙文件搜索技术方案.pdf' '2025年度总结报告.docx' '接口API文档.md' '数据分析.csv' '合同扫描件.pdf' '个人简历.pdf'; do touch '$BASE/Documents/\$f'; done"

echo "[创建] 下载"
"$HDC" shell "for f in 'DevEco Studio 安装包.exe' 'rust-1.100.1.tar.gz' '测试图片_风景.jpg' '安装包.apk' '开源许可证.txt'; do touch '$BASE/Download/\$f'; done"

echo "[完成] 当前文件数"
for d in Desktop Documents Download; do
  printf "  %s: " "$d"
  "$HDC" shell "ls -1 $BASE/$d 2>/dev/null | wc -l"
done
echo "提示：在应用里点'重新扫描'让引擎索引新文件。"
