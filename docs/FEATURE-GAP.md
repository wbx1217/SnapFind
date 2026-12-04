# 功能差距盘点（参考文档 vs 当前工程）

盘点范围：`D:\文档\笔记仓库\文件搜索` 下 6 份文档。对照对象：`fileSearch_ohos` 当前 V1 实现（2026-12-04）。结论按"取舍 / 漏项 / 进阶"三类区分。

## 一、V1 明确砍掉的取舍（不是 bug，别误当漏项）

这些是 V1 决策时主动放弃的重型设计，当时理由是"先跑通授权→扫描→边扫边搜主闭环，不引入 rkyv/mmap/双缓冲"。文档里篇幅很大，但重新纳入属于架构升级，不是补漏。

| 文档功能 | 当前状态 | 重新纳入的代价 |
|---|---|---|
| rkyv + mmap 缓存秒开 | 未实现，每次冷启动全量扫 | 需引入 rkyv/memmap2，处理缓存失效与沙箱清理 |
| arc-swap 双缓冲 + 原子替换 | 未实现，用 generation + clear 原地重建 | 需重写 `index.rs`/`engine.rs` 并发模型 |
| 24B 紧凑 FileEntry + name_arena | 未实现，直接存完整 path String | 需重写坐标回溯拼路径，风险高（文档自身也承认 jwalk 不保证父先于子） |
| getResultsSlice 分页 | 未实现，一次回最多 500 条 | 需改 NAPI 协议为"search 回数量 + slice 取数"，DataSource 重写 |
| search_seq 搜索取消 | 未实现，用 120ms 防抖 | 需把同步 search 改成异步/分片并检查序号 |
| 零分配分类热路径 | 未实现，用 `to_ascii_lowercase()` | 纯 Rust 局部优化，代价小 |
| 扩展名全集（csv/et/ofd/psd/arw/zst/ets...） | 部分，当前表较小 | 低代价，纯数据补充 |

## 二、真正漏掉的功能（V1 没明确砍，但文档要求且当前没有）

这些是讨论"还没做完"时应该优先看的。

| 功能 | 来源文档 | 当前状态 | 归属层 |
|---|---|---|---|
| 点击/双击条目打开文件 | 2.ArkUI 主界面 | TODO V2 | domain + data/service |
| Enter / ↑↓ 键盘导航 | 2.ArkUI 主界面 | 未实现 | viewmodel + components |
| 搜索结果展示修改时间 | 2.ArkUI 主界面 | 只显示 size | components |
| 底部状态栏（耗时/命中数/扫描进度） | 2.ArkUI 主界面 | 只有"找到 N 个结果"和顶部索引数 | components |
| 目录黑名单剪枝（node_modules/.git...） | 1.Rust 源码 + 设计文档 | **已实现**：三档默认名单（依赖/系统默认开、产物默认关）+ 自定义名单，逐项可开关；Rust 只做匹配与剪枝（ADR-003） | native/blacklist + scanner；策略在 domain/ExcludePolicy |
| 自定义目录 Picker + URI 持久化 | 4.设置弹窗 | **已实现**（根授权 + Preferences） | data + domain |
| Preferences 持久化目录配置 | 4.设置弹窗 | **已实现**（只存 uri/path/label） | data |
| 冷启动 URI 权限自动激活 | 4.设置弹窗 | **已实现**（跨重启实测有效） | data/service |
| 目录树勾选任意层级子目录 | 4.设置弹窗 | **已实现**：懒加载树 + 三态勾选 + 包含/排除双集合 | data + domain |
| 失效目录自动清理 | 4.设置弹窗 | 未实现（失效表现为索引为空） | domain |
| 多关键词高亮区间合并（重叠/相邻） | 5.高亮渲染 | 部分：只高亮每个词的首次命中，未收集全部出现 | common/util + native/query |
| HighlightText 独立组件 | 5.高亮渲染 | 内联在 ResultList | components |
| getCategoryMasks 由 Rust 导出 | 1.Rust 源码 | ArkTS 侧硬编码常量 | native + common/constants |
| 类型胶囊多选（位或） | 设计文档 | 只支持单选 | viewmodel |
| 高频目录优先排序 | 设计文档 | 空查询按 mtime 排，非目录优先级 | native/query |

## 三、文档末尾提到的进阶扩展

- 全局快捷键（Alt + Space）唤起 + 窗口失焦自动隐藏 —— 文档 5 结尾
- Ctrl + C 复制文件本体到剪贴板 —— 文档 5 结尾

## 四、待决策的顶层分支（grill 用）

1. **架构底座分支**：第一类取舍（rkyv/双缓冲/分页/紧凑布局）现在是否重新纳入？影响后续所有功能的数据模型。
2. **目录范围分支**（已实施，见 `docs/adr/ADR-001-directory-scope-and-permission.md`）：一次性 Picker 选"个人"目录根 + 持久化授权，替代三次权限弹窗；当前默认勾选桌面/文档/下载，任意层级目录树勾选待做。
   - **已决策 A：直接替代**——已移除 READ_WRITE_DESKTOP/DOCUMENTS/DOWNLOAD 三权限，全走 Picker URI 授权（`module.json5` 现在只剩 `FILE_ACCESS_PERSIST`）。
   - **已决策 B：任意层级子文件夹**——树形浏览个人目录，可勾选任意层级文件夹作为索引根（待实现）。
   - **命门实测结论：通过**。2in1 上 Picker 需走 `存储位置 → user → 个人`（「主页」不可选）；`URI → /storage/Users/currentUser`；Rust readdir 用户根成功；`FILE_ACCESS_PERSIST` 为 normal/system_grant，声明即授予；**跨重启授权仍有效**，冷启动无需重新选目录。
   - 已决策 C：任意层级子文件夹用**根授权 + fileIo 递归枚举**（根 URI 覆盖整棵子树，不需要逐个 Picker）。
3. **交互分支**：打开文件、键盘导航、状态栏、列字段，做哪些、什么顺序。
4. **高亮正确性分支**：是否要补全"多关键词全部出现 + 重叠合并"，还是保持当前首次命中。
