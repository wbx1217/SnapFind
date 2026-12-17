# 术语表（GLOSSARY）

本表锁定"参考文档用语"与"当前工程实现"的对应关系。讨论功能时以本表的"本工程口径"为准，避免把文档里的概念直接套到当前实现上。

| 术语 | 文档口径 | 本工程口径（2026-12-06） |
|---|---|---|
| FileEntry | 24B 紧凑结构（name_offset + parent 坐标 + category），无堆指针 | `model.rs` 的 16B `CompactEntry` + `UniqueName`（16B 去重名池 + 32-bit `char_mask` + 按需 `pinyin_arena`，含音节边界位图）+ 16B `MetaCell`（`size`/`mtime` + 单字原子 `word` seqlock） |
| IndexChunk / Arena | 4096 条不可变分块 + `name_arena` 字节池 | `model.rs` 的不可变 `IndexStore`（去重父目录表 + CSR 目录索引 + 唯一名去重池），搜索时 O(1) `Arc::clone` |
| 双缓冲 / arc-swap | 前台 FrontStore + 后台 BackStore，扫完原子替换 | `index.rs` 在写锁内原子替换 `Arc<IndexStore>`，配合两阶段扫描（命名空间提交 + 后台 `fstatat` 元数据校准） |
| 缓存秒开 | rkyv + mmap 冷启动 <5ms | V4 双文件：`index.v4.<id>.ro` 只读 `mmap`（打开时 O(N) 结构/UTF-8 校验，不设 CRC）+ `index.v4.meta` 元数据侧车 + `index.v4.manifest` 原子清单；退后台 `flushSnapshot`，旧格式自动重建（见 `docs/SPEC-MMAP-INDEX-V4.md`） |
| search_seq 取消 | 每次输入递增序号，旧搜索在分块间隙中止 | 已实现：`searchAsync` 基于 `napi AsyncTask` + 20ms 防抖 + `SearchSeqGate` + 16K 分块 `latest_search_seq` 取消 + `within` 递增收窄缓存 |
| getResultsSlice | search 只回命中数，UI 按 offset/limit 取可见切片 | `search()` 一次回传最多 `MAX_RESULTS=200` 条完整 `SearchHit`，前端按 20/50/100/200 切片展示 |
| FileCategory | u8 位掩码，Folder=1<<0、Document=1<<1... | `file_kind.rs` u32 位掩码，Document=1<<0、Folder=1<<6（值不同，语义一致） |
| 分类零分配 | 栈上 `[u8;10]` 小写化，扫描热路径零堆分配 | `classify_lower()` 复用扫描期已小写化的文件名 + `OnceLock<HashMap>` O(1) 查表 |
| 目录黑名单剪枝 | `process_read_dir` 跳过 node_modules/.git 等 | 已实现：Rust 只做名字匹配与剪枝，名单由 ArkTS 策略层传入（ADR-003） |
| onIndexUpdated | TSFN 节流 120ms 主动回调，替代轮询 | TSFN 已移除，统一由 ArkTS 侧 500ms `setInterval` 轮询 `getStatus` 刷新 |
| ScanRootEntry | 内置目录 + 自定义目录（含 `uri`/`isBuiltIn`） | `ScanRoot` 是由授权根派生的子目录（Desktop/Documents/Download），不含 uri |
| Preferences 持久化 | 自定义目录存 Preferences，冷启动 `activatePermission` 自动激活 | 已实现：`RootAuthStore` 只存 uri/path/label，冷启动 activate 实测有效 |
| openFileItem | `fileUri.getUriFromPath` + `startAbility(viewData)` + 双击/Enter | 已实现：`FileActionService` 支持打开文件/定位目录/系统快速预览（Space）/复制路径（Ctrl+Shift+C）/复制文件（Ctrl+C，UDMF FileUri）/移入系统回收站（二次确认，主工作台与快搜）/ShareKit 与碰一碰分享；Treemap 只读，不提供复制文件与删除 |
| 高亮区间 | 前端对文件名做多关键词区间合并 | Rust `query.rs` 收集全部命中并合并重叠/相邻区间，转 UTF-16 码元回传，前端 `buildHighlightSegments` 切 Span |
| 搜索语法 | 空格分词 AND + 类型位掩码 | 已升级：`query_parser.rs` + `QueryTokens.ets` 统一支持 `ext:`/`*.`/`type:`/`size:`/`dm:`/`file:`/`folder:`/`in:`/`dir/name`/`'exact` 与内联 Token 胶囊；同键 `size:`/`dm:`/`in:` 取交集，冲突/空交集短路为空；支持中文拼音（音节边界起点的全拼/首字母，含多音字全部读音组合）与 `Frecency` 智能相关度排序；跳字模糊收于底部「相似结果」折叠行；`Overlay` 增量层支持 `ENOENT`、目录 tombstone 隐藏与局部刷新 |
| 授权根 | 文档称「自定义目录」/「个人目录根」 | 一次 Picker 选中的目录（实际为 `存储位置 → user → 个人`），URI 持久化后覆盖其整棵子树 |
| 索引根 | 文档未区分 | 真正交给 Rust 扫描的目录，由勾选结果归一化得出，不等于用户点的每个节点 |
| 包含集合 / 排除集合 | 文档未涉及 | 三态勾选的结果：include 为要搜的根；exclude 为父已被包含、但被单独取消的子目录 |
| 最小根集合归一化 | 文档未涉及 | `SelectionModel.normalize()` 去重并移除被祖先覆盖的 include 与无效 exclude |
| 默认排除名单 | 文档的「目录黑名单」 | 依赖与包缓存（默认开，可逐项开关）+ 系统与回收站（`SYSTEM_ALWAYS_EXCLUDES` 固定排除，不可关闭） |
| 自定义排除名单 | 文档未涉及 | 用户自行增删的目录名清单，与启用中的默认项合并为「生效名单」后统一剪枝 |
| 生效名单 | 文档未涉及 | 启用中的默认项 + 自定义项去重后的结果，是界面灰显与扫描剪枝的唯一依据（`ExcludePolicy.effectiveNames`） |
| 冲突（名字排除 vs 勾选） | 文档未涉及 | 显式勾选某节点后再排除同名 → 拒绝添加；父级覆盖后排除子目录名 → 允许（全选挖洞） |
| 懒加载目录树 | 文档未涉及 | 打开只读当前层，展开箭头才读下一层；每层有显示上限，深度不预加载 |
| 结果身份 | 文档未涉及 | 列表行的唯一标识，取 `SearchHit.path`。现行 `Repeat<ResultItem>(hits).each(...).key(path).virtualScroll()` 的 item key 只用它，不参与「这一行画什么」的判断 |
| 结果项（ResultItem） | 文档未涉及 | 一条结果的行状态对象：`readonly path` + `@Trace hit/ranges/showDivider`。同一 path 跨多次查询复用同一实例 |
| 增量通知 | 文档未涉及 | 现行实现由 `domain/ResultMerge.ets` 的 `planMerge` 计算复用/新建/丢弃，`Repeat` 按 path 对齐刷新；早期 `ListDiff` + 手写 `IDataSource` 已删除（历史见 ADR-005） |
| 主动刷新 / 被动刷新 | 文档未涉及 | 主动＝用户改关键词或切类型筛选 → 回顶部（`scrollResetToken`）；被动＝扫描增量、500ms 轮询重查 → 保持当前滚动位置 |
| 整体重载 | 文档未涉及 | 历史概念：`LazyForEach` 时代差异操作数 ≥120 时 `onDataReloaded()`。迁到 `Repeat` 后不再有手写整体重载，改由查询主动重置 + `ResultMerge` 复用控制 |
| 分割线标志 | 文档未涉及 | `ResultItem.showDivider`，由数据源按「后面还有没有行」写入。不用 index 判断，因为行不会因末尾增删而重建 |
