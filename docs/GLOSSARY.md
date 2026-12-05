# 术语表（GLOSSARY）

本表锁定"参考文档用语"与"当前工程实现"的对应关系。讨论功能时以本表的"本工程口径"为准，避免把文档里的概念直接套到当前实现上。

| 术语 | 文档口径 | 本工程口径 |
|---|---|---|
| FileEntry | 24B 紧凑结构（name_offset + parent 坐标 + category），无堆指针 | `model.rs` 的 `FileEntry`，直接存 `name`/`name_lower`/完整 `path` String |
| IndexChunk / Arena | 4096 条不可变分块 + `name_arena` 字节池 | 无分块结构，`index.rs` 用单个 `Vec<FileEntry>` + 2048 批量写入 |
| 双缓冲 / arc-swap | 前台 FrontStore + 后台 BackStore，扫完原子替换 | `engine.rs` 用 generation 原子计数，重扫时 `clear()` 后原地重建 |
| 缓存秒开 | rkyv + mmap 冷启动 <5ms | V1 不持久化，每次启动纯内存全量扫 |
| search_seq 取消 | 每次输入递增序号，旧搜索在分块间隙中止 | ArkTS 侧 120ms 防抖；Rust 搜索是同步短任务，无序号取消 |
| getResultsSlice | search 只回命中数，UI 按 offset/limit 取可见切片 | `search()` 一次回传最多 `MAX_RESULTS=500` 条完整 `SearchHit` |
| FileCategory | u8 位掩码，Folder=1<<0、Document=1<<1... | `file_kind.rs` u32 位掩码，Document=1<<0、Folder=1<<6（值不同，语义一致） |
| 分类零分配 | 栈上 `[u8;10]` 小写化，扫描热路径零堆分配 | `to_ascii_lowercase()` 产生 String，V1 未做零分配优化 |
| 目录黑名单剪枝 | `process_read_dir` 跳过 node_modules/.git 等 | 已实现：Rust 只做名字匹配与剪枝，名单由 ArkTS 策略层传入（ADR-003） |
| onIndexUpdated | TSFN 节流 120ms 主动回调，替代轮询 | TSFN 回调已注册但实际靠 500ms `setInterval` 轮询 status 刷新 |
| ScanRootEntry | 内置目录 + 自定义目录（含 `uri`/`isBuiltIn`） | `ScanRoot` 是由授权根派生的子目录（Desktop/Documents/Download），不含 uri |
| Preferences 持久化 | 自定义目录存 Preferences，冷启动 `activatePermission` 自动激活 | 已实现：`RootAuthStore` 只存 uri/path/label，冷启动 activate 实测有效 |
| openFileItem | `fileUri.getUriFromPath` + `startAbility(viewData)` + 双击/Enter | 未实现，列表 `onClick` 仍是 TODO V2 |
| 高亮区间 | 前端对文件名做多关键词区间合并 | Rust 回传 UTF-16 码元 range，前端 `buildHighlightSegments` 切 Span |
| 搜索语法 | 空格分词 AND + 类型位掩码 | 一致；另有空查询按 mtime 倒序默认列表（文档未提） |
| 授权根 | 文档称「自定义目录」/「个人目录根」 | 一次 Picker 选中的目录（实际为 `存储位置 → user → 个人`），URI 持久化后覆盖其整棵子树 |
| 索引根 | 文档未区分 | 真正交给 Rust 扫描的目录，由勾选结果归一化得出，不等于用户点的每个节点 |
| 包含集合 / 排除集合 | 文档未涉及 | 三态勾选的结果：include 为要搜的根；exclude 为父已被包含、但被单独取消的子目录 |
| 最小根集合归一化 | 文档未涉及 | 去掉被祖先覆盖的 include 与被 exclude 覆盖的根；因 `index.rs::append` 无去重，父与子同传会产生重复条目 |
| 默认排除名单 | 文档的「目录黑名单」 | 分三档的目录名清单：依赖与包缓存、系统与回收站（默认开）、构建产物（默认关）。每项可单独开关 |
| 自定义排除名单 | 文档未涉及 | 用户自行增删的目录名清单，与启用中的默认项合并为「生效名单」后统一剪枝 |
| 生效名单 | 文档未涉及 | 启用中的默认项 + 自定义项去重后的结果，是界面灰显与扫描剪枝的唯一依据（`ExcludePolicy.effectiveNames`） |
| 冲突（名字排除 vs 勾选） | 文档未涉及 | 显式勾选某节点后再排除同名 → 拒绝添加；父级覆盖后排除子目录名 → 允许（全选挖洞） |
| 懒加载目录树 | 文档未涉及 | 打开只读当前层，展开箭头才读下一层；每层有显示上限，深度不预加载 |
| 结果身份 | 文档未涉及 | 列表行的唯一标识，取 `SearchHit.path`。`LazyForEach` 的键值只用它，不参与「这一行画什么」的判断 |
| 结果项（ResultItem） | 文档未涉及 | 一条结果的行状态对象：`readonly path` + `@Trace hit/ranges/showDivider`。同一 path 跨多次查询复用同一实例 |
| 增量通知 | 文档未涉及 | 一次搜索只发出 insert/delete（必要时整体重载），而不是 `onDataReloaded` 一把梭；差异由 `domain/ListDiff` 计算 |
| 主动刷新 / 被动刷新 | 文档未涉及 | 主动＝用户改关键词或切类型筛选 → 回顶部；被动＝扫描增量、500ms 轮询重查 → 保持当前滚动位置 |
| 整体重载 | 文档未涉及 | `onDataReloaded()`，重建所有子节点并按键值比对。只在差异操作数 ≥120（结果集几乎全换）时使用 |
| 分割线标志 | 文档未涉及 | `ResultItem.showDivider`，由数据源按「后面还有没有行」写入。不用 index 判断，因为行不会因末尾增删而重建 |
