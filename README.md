<div align="center">

# 闪搜 · SnapFind

**面向 HarmonyOS PC 的极速本地文件搜索与空间分析工具**

Rust 零拷贝 mmap 引擎 × 原生 ArkUI V2 桌面体验 · 毫秒级检索 · 纯本地零上传

[![Platform](https://img.shields.io/badge/HarmonyOS%20PC-6.0.0(20)+-0A59F7?style=flat-square)](https://developer.huawei.com/)
[![Engine](https://img.shields.io/badge/Engine-Rust%20N--API-DEA584?style=flat-square&logo=rust&logoColor=white)](./native)
[![UI](https://img.shields.io/badge/UI-ArkTS%20%2F%20ArkUI%20V2-3178C6?style=flat-square)](./entry)
[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg?style=flat-square)](./LICENSE)
[![GitHub stars](https://img.shields.io/github/stars/wbx1217/SnapFind?style=flat-square)](https://github.com/wbx1217/SnapFind/stargazers)
[![GitHub issues](https://img.shields.io/github/issues/wbx1217/SnapFind?style=flat-square)](https://github.com/wbx1217/SnapFind/issues)

[核心特性](#-核心特性) · [搜索语法](#-搜索语法) · [键盘快捷键](#-键盘快捷键) · [构建与验证](#-构建与验证) · [隐私承诺](#-隐私与权限承诺) · [反馈与支持](#-反馈与支持)

</div>

---

## ✨ 核心特性

### ⚡ 毫秒级检索 & 极低后台内存
- **V5 零拷贝 mmap 常驻架构**：只读命名空间（`.ro`）与 4B 紧致元数据（`.meta` + 大文件溢出表）全部零拷贝映射到只读内存页，校准落盘后释放全部匿名堆；退后台或托盘闲置自动清扫运行期缓存并回收干净页，百万级文件后台常驻依然轻盈。
- **两阶段扫描 + 增量剪枝**：阶段一秒级建立可搜索引，阶段二后台异步校准大小与修改时间，支持目录级增量剪枝与视口级按需水合，二次启动冷恢复仅需数毫秒。
- **60 秒按需静默增量刷新**：返回主窗口或唤起全局快搜且距上次同步满 60 秒时，按需静默执行增量刷新；磁盘无变化时零闪烁，快搜内置选行防误触锁，不打断当前键盘操作。
- **短词自适应加速**：多词 AND 匹配、高频 1~2 字符短词自适应直扫、UTF-16 精准高亮合并与流式有界 Top-K。

### 🔤 懂中文、懂容错、越用越顺手
- **拼音 / 首字母 / 多音字直搜**：不用切换输入法，输入全拼（`baogao`）、首字母（`bg`）或多音字（`yinhang` / `yinxing`、`zhuolu`）均可直接命中并精准高亮对应汉字。
- **表头排序与精准筛选**：提供 Everything 风格「名称 / 大小 / 修改日期」三列可点击排序表头，配合顶栏「筛选」毛玻璃弹层（大小、修改时间、显示数量）及左侧智能分类与索引目录实时过滤。
- **相似结果兜底**：漏字或拼错（如 `rprt` 搜 `report.pdf`）且无精确命中时，自动呈现不重复的模糊相似结果；前缀加单引号（如 `'report`）可切换严格字面模式。

### 🚀 全局快速搜索浮窗 & 托盘常驻
- **随按随搜**：在任意应用或桌面按下 `Alt + Q`（可在「偏好设置」中切换至 `Alt + Space`、`Ctrl + Alt + Q` 等 5 套预设）即可在屏幕中央唤起极简无边框搜索框，实时展示 Top-7 命中，回车直达、`Esc` 或失焦即收起。
- **系统托盘联动**：开启「关闭主窗口时隐藏到托盘」后常驻系统状态栏；关闭开关则立即移除托盘图标并随主窗关闭退出，不留后台残留。

### 📊 空间分布可视化（Treemap）
- **复用索引零二次扫描**：一键切入空间分布视图，实时呈现最多 6 层嵌套目录占比，支持按「占用体积」与「文件数量」双维度切换。
- **交互式下钻与即时清理**：支持鼠标滚轮缩放、点击逐层深入、面包屑回退、右侧类型构成统计与大项排行；支持一键「在列表中查看此目录」，以及在详情栏或画布右键直接「删除」大文件与目录（二次确认移入回收站并即时刷新空间占比）。

### 🖥️ 原生鸿蒙桌面效率体验
- **内联条件胶囊与清爽工作台**：搜索框内输入条件后敲空格自动转为可删除的小标签，匹配总数内联显示在搜索框内，左下角静默展示索引状态与手动增量更新入口，告别视觉干扰。
- **精细范围与排除管理**：基于 `DocumentViewPicker` 一次持久化授权，通过异步懒加载目录树三态勾选任意子目录（支持「全选挖洞」），内置常见开发依赖/缓存排除规则并支持自定义排除目录名；全量重建索引收口在「偏好设置」中按需使用。
- **高效批量与文件操作**：支持 `Ctrl` / `Shift` 列表多选与右键批量菜单（`批量复制 N 项` / `批量删除 N 项`）、二次确认删除（移入系统回收站）、系统快速预览（`Space`）、打开所在目录、复制路径、系统分享及碰一碰分享；适配深浅色模式与响应式布局。

---

## 🔍 搜索语法

无需记忆复杂语法也能直接上手；需要精准定位时，在搜索框输入以下条件并敲空格即可自动转为条件标签：

| 语法 | 示例 | 说明 |
| --- | --- | --- |
| 拼音 / 首字母 | `baogao`、`bg`、`yinxing` | 免切输入法搜索中文文件名，支持常见多音字 |
| 多关键词 AND | `2026 报告 pdf` | 空格分隔，同时满足全部关键词 |
| 按后缀筛选 | `ext:pdf;docx`、`*.png` | 筛选指定扩展名（支持中文冒号 `ext：`） |
| 按类型筛选 | `type:图片`、`type:doc;pdf` | 按文档、图片、视频、音频、压缩包、代码、文件夹筛选 |
| 按大小筛选 | `size:<10mb`、`size:>1gb`、`size:1mb..50mb` | 按文件体积范围过滤 |
| 按时间筛选 | `dm:今天`、`dm:7d`、`dm:2026-11` | 按修改时间（今天 / 近 N 天 / 年月 / 日期区间）过滤 |
| 限定目录 | `文档/报告`、`in:Documents` | 在指定目录名或路径前缀下检索 |
| 文件 / 文件夹 | `file:`、`folder:` | 仅搜文件或仅搜文件夹 |
| 严格字面模式 | `'report` | 前缀单引号，仅匹配字面内容，不触发拼音与相似兜底 |

---

## ⌨️ 键盘快捷键

### 主工作台
| 快捷键 | 功能说明 |
| --- | --- |
| `Ctrl + F` | 聚焦搜索框并开始输入 |
| `↑` / `↓` | 切换选中搜索结果并自动滚入视口 |
| `Enter` | 打开当前选中的文件或目录 |
| `Space` | 调用系统快速预览当前选中文件 |
| `Ctrl + C` / `Ctrl + Shift + C` | 复制选中文件（支持多选批量复制） / 复制完整路径 |
| `Delete` | 将选中文件或目录移入系统回收站（二次确认） |
| `Esc` | 依次关闭弹层 → 清空多选 → 清空关键词 → 清空标签 → 退出焦点（空间分布下重置缩放） |

### 全局快速搜索浮窗
| 快捷键 | 功能说明 |
| --- | --- |
| `Alt + Q`（默认） | 全局唤起 / 收起快速搜索浮窗（可在偏好设置切换预设） |
| `↑` / `↓` / `Enter` | 切换命中项并直接打开 |
| `Ctrl + P` | 快速预览当前命中文件 |
| `Ctrl + K` | 打开动作菜单（打开 / 预览 / 复制 / 定位 / 删除等） |
| `Ctrl + Enter` | 无损移交当前搜索条件至主窗口查看全部结果 |
| `Esc` | 关闭动作菜单或收起快速搜索浮窗 |

---

## 🛠️ 构建与验证

### 环境要求
- **DevEco Studio**（HarmonyOS SDK `26.0.0` 及以上，含 Native SDK）
- **Node.js ≥ 22.18**（或 ≥ 23.6，用于运行领域层单测与契约门禁）
- **Rust ≥ 1.88** + [`ohrs`](https://ohos.rs/)（仅在修改 `native/src/` 后重新编译 `.so` 时需要）

### 快速运行
仓库已预置编译好的 `arm64-v8a` 与 `x86_64` 原生引擎产物（`entry/libs/`）：
1. 克隆仓库并用 DevEco Studio 打开 `fileSearch_ohos` 目录；
2. 配置本机自动签名（`.sign/` 已加入 `.gitignore`，不会入库）；
3. 连接 HarmonyOS PC 真机或 2in1 模拟器，点击 **Run** 即可运行。

### 验证与打包命令

```bash
# 全量验证门禁（Rust 单测 + 0 warning + .so 新鲜度 + domain-guard + N-API 契约 + HAP / ohosTest 编译）
node tools/verify-all.mjs

# 修改了 native/src/ 时，先交叉编译 arm64-v8a + x86_64 原生库再跑全量门禁
node tools/verify-all.mjs --native

# 单独运行各项测试
cargo test --manifest-path native/Cargo.toml   # Rust 引擎单元测试
node tools/domain-guard/run.mjs                # ArkTS 领域层纯逻辑护栏测试
node tools/contract-check.mjs                  # N-API 四向契约静态检查
```

> Windows 提示：若本机默认 `hvigorw` 缓存报 `@ohos\hvigor\bin\hvigor.js` `ENOENT`，可设置环境变量 `HVIGOR_USER_HOME` 指向专用缓存目录后再执行 `node tools/verify-all.mjs`。

---

## 🔒 隐私与权限承诺

- **纯本地、零网络、零遥测**：所有文件索引、检索、拼音解析与空间分析均在本地完成，不申请联网权限，不上传任何文件名、路径或文件内容。
- **最小化权限**：仅使用持久化目录授权（`FILE_ACCESS_PERSIST`，仅访问你通过系统选择器明确授权的目录）与置顶快搜浮窗（`WINDOW_TOPMOST`），零受限 ACL 权限。
- 详细说明请参阅 [PRIVACY.md](./PRIVACY.md)。

---

## 💬 反馈与支持

如果你在使用中遇到任何问题、有好用的功能建议，或者发现可以继续压榨性能的地方，欢迎随时前往 GitHub 仓库交流：

- 🐛 **问题反馈 / 功能建议**：[提交 Issue](https://github.com/wbx1217/SnapFind/issues)
- ⭐ **喜欢闪搜？** 欢迎给 [wbx1217/SnapFind](https://github.com/wbx1217/SnapFind) 点一颗 **Star**，这对独立开发者来说是最大的鼓励！

---

## 📄 开源协议

本项目基于 [GNU General Public License v3.0 (GPL-3.0)](./LICENSE) 协议开源。你可以自由使用、学习与修改本项目代码；若你分发修改后的版本或衍生作品，请同样在 GPL-3.0 协议下开源。
