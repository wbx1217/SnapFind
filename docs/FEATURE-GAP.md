# 功能差距盘点（参考文档 vs 当前工程）

盘点范围：`D:\文档\笔记仓库\文件搜索` 下 6 份文档。对照对象：`fileSearch_ohos` 当前实现（2026-12-06 更新）。结论按"取舍 / 漏项 / 进阶"三类区分。

## 一、V1 明确砍掉的取舍（不是 bug，别误当漏项）

这些是 V1 决策时主动放弃的重型设计，当时理由是"先跑通授权→扫描→边扫边搜主闭环，不引入 rkyv/mmap/双缓冲"。文档里篇幅很大，但重新纳入属于架构升级，不是补漏。

| 文档功能 | 当前状态（2026-12-06） | 说明 |
|---|---|---|
| rkyv + mmap 缓存秒开 | **已用自研二进制快照替代**（`snapshot.rs`） | 前缀压缩 + CRC 校验，冷启动约 ~200ms 秒开 |
| arc-swap 双缓冲 + 原子替换 | **已实现**（`Arc<IndexStore>` 原子替换） | 命名空间阶段原子切换，搜索零阻塞 |
| 24B 紧凑 FileEntry + name_arena | **已实现**（16B `CompactEntry` + 双字节池） | 每条 ~70~90B，内存降约 5 倍 |
| getResultsSlice 分页 | 未实现，一次回最多 200 条（`MAX_RESULTS=200`） | 配合流式 Top-K 与前端 20/50/100/200 展示切换已满足桌面场景 |
| search_seq 搜索取消 | 未实现，用 120ms 防抖 | 紧凑索引搜索为毫秒/亚毫秒级同步短任务 |
| 零分配分类热路径 | **已优化**（`classify_lower` 复用已小写名 + `OnceLock` 哈希表） | 扫描热路径无额外分配 |
| 扩展名全集（csv/et/ofd/psd/arw/zst/ets...） | 部分，当前表覆盖常见 6 类 | 低代价，可按需补充 |

## 二、真正漏掉的功能（V1 没明确砍，但文档要求且当前没有）

这些是讨论"还没做完"时应该优先看的。

| 功能 | 来源文档 | 当前状态 | 归属层 |
|---|---|---|---|
| 点击/双击条目打开文件 | 2.ArkUI 主界面 | **已实现**（单击预览、双击/Enter 打开、Space 快速预览、ShareKit/碰一碰分享） | data/service + components |
| Enter / ↑↓ 键盘导航 | 2.ArkUI 主界面 | **已实现**（`Ctrl+F`、`↑/↓`、`Enter`、`Space`、`Ctrl+Shift+C`、`Esc`） | pages/Index + viewmodel |
| 搜索结果展示修改时间 | 2.ArkUI 主界面 | **已实现**（结果行与右侧预览区均展示 size + mtime，支持视口水合） | components + native/hydrate |
| 底部状态栏（耗时/命中数/扫描进度） | 2.ArkUI 主界面 | 主动精简：状态与刷新收口至顶栏 `IndexStatusPill` + 列表头计数 | components |
| 目录黑名单剪枝（node_modules/.git...） | 1.Rust 源码 + 设计文档 | **已实现**：依赖组可逐项开关 + 系统目录固定排除 + 自定义名单（ADR-003） | native/blacklist + scanner；策略在 domain/ExcludePolicy |
| 自定义目录 Picker + URI 持久化 | 4.设置弹窗 | **已实现**（根授权 + Preferences） | data + domain |
| Preferences 持久化目录配置 | 4.设置弹窗 | **已实现**（只存 uri/path/label） | data |
| 冷启动 URI 权限自动激活 | 4.设置弹窗 | **已实现**（跨重启实测有效） | data/service |
| 目录树勾选任意层级子目录 | 4.设置弹窗 | **已实现**：右侧抽屉 `DirectoryScopeSheet` + 懒加载树 + 三态勾选 | data + domain + components |
| 失效目录自动清理 / 不可用提示 | 4.设置弹窗 | 未实现（Rust 静默跳过并计入 `errors.walk`，UI 暂未展示横幅） | native + domain |
| 多关键词高亮区间合并（重叠/相邻） | 5.高亮渲染 | **已实现**（`query.rs` 收集全部出现并合并重叠区间） | common/util + native/query |
| HighlightText 独立组件 | 5.高亮渲染 | 内联在 `ResultRow.ets` | components |
| getCategoryMasks 由 Rust 导出 | 1.Rust 源码 | ArkTS 侧硬编码常量（`SearchKinds.ets`） | native + common/constants |
| 类型胶囊多选（位或） | 设计文档 | 只支持单选（侧边栏单选分类 + 顶部多选后缀） | viewmodel |
| 高频目录优先排序 | 设计文档 | 空查询按 mtime 排，支持名称/修改时间/大小三种排序 | native/query |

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
