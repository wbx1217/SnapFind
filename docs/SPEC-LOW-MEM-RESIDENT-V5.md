# SPEC-LOW-MEM-RESIDENT-V5：极致低内存常驻、元数据零堆映射与搜索加速

> 状态：Draft（待用户确认测试接缝与范围后实施）  
> 目标版本：V5 索引引擎演进（向后兼容自动重建 V4 快照）  
> 前置规格：`SPEC-MMAP-INDEX-V4.md`、`SPEC-QUICK-LAUNCHER.md`、`SPEC-SEARCH-V2.md`

---

## Problem Statement

作为一款在 HarmonyOS PC 上后台常驻托盘、随时通过全局热键秒搜的本地文件搜索应用，SnapFind 在 120 万文件规模下存在以下体验与资源痛点：

1. **后台常驻匿名堆内存偏高，无法被系统回收**：虽然 V4 架构已将只读命名空间切入零拷贝 `mmap`，但每个条目的元数据（16 字节/条，120 万条约 19.2 MB）和目录时间戳表（约 2.4 MB）仍永久驻留在进程匿名堆中，操作系统无法通过页回收机制压低常驻 RSS；同时，后台闲置时宽泛查询收窄缓存与空间分布聚合树缓存未主动释放，额外占住 5~20 MB 堆内存。
2. **极短高频词搜索仍有额外开销**：输入 1~2 个高频字符（如 `a`、`e`）时，引擎仍固定执行“全量唯一名预匹配 + 构造中间命中表 + 二次条目查表”的两阶段流程，当大多数唯一名都通过字符掩码过滤时反而引入多余开销。
3. **目录树异步展开存在双重目录读取**：懒加载目录树在后台线程中先探测目录可读性、再重新打开同一目录列举子项，造成双倍系统调用开销与极窄的两次读取竞态窗口。

---

## Solution

将 SnapFind 演进为面向后台常驻场景的**近零匿名堆内存**架构，并同步补齐短词搜索自适应路径与单次目录列举：

1. **目录树单次读取**：将目录可读性探测与子目录列举合并为单次 `read_dir` 原子操作，消除双重 I/O 与竞态。
2. **后台闲置全量缓存清扫**：在 `trimMemory`（退后台 / 托盘闲置触发及落盘热切换后）除了对只读映射页调用 `MADV_DONTNEED` 外，一并清空搜索收窄缓存与空间分布聚合缓存，并收缩可释放的运行期容器，让常驻进程在闲置时释放所有非必要内存。
3. **目录时间戳按需驻留**：`dir_metas` 仅在扫描与增量剪枝阶段使用；落盘完成后从常驻索引中释放匿名堆，下一次增量扫描启动时再从磁盘元数据文件按需读取。
4. **元数据 4B 紧致化与校准后只读 `mmap`（V5 元数据引擎）**：
   - 将常规文件大小压为 4 字节 `u32`（`>= 4 GiB - 1` 的极少数大文件进入紧凑溢出表），元数据侧车与内存视图体积近乎减半；
   - 阶段二元数据校准完成并落盘后，将只读元数据视图原子切换为只读 `mmap` 文件映射并释放 19.2 MB 匿名堆 `Vec`；运行期仅对视口水合（`hydratePaths`）或增量变更触碰到的极少数条目写入轻量覆盖小表（overlay），使 120 万文件常驻匿名堆降至接近 0。
5. **短词搜索自适应采样跳过**：对 1~2 字符短词在唯一名池中均匀采样极小样本（~4096 项，耗时约 20 µs），若字符掩码通过率 ≥ 50%，直接跳过唯一名第一遍、走逐条扫描路径，提升高频短词的实时输入响应速度。

---

## User Stories

1. As a HarmonyOS PC user keeping SnapFind in the system tray all day, I want idle background memory usage to drop as close to zero anonymous heap as possible, so that SnapFind never competes with my foreground apps for RAM.
2. As a user with 1.2 million indexed files, I want memory usage to drop visibly right after the initial scan and metadata calibration finish saving to disk, so that the app does not stay bloated after indexing completes.
3. As a user who previously opened the Treemap view or ran a broad search before closing the main window to tray, I want those temporary caches to be freed automatically once the app goes idle, so that unused view caches do not linger in memory.
4. As a user who searches immediately after the app has been idle in the tray, I want search and Quick Search to stay accurate and responsive without losing any indexed files or metadata, so that low-memory residency never degrades usability.
5. As a user sorting or filtering by file size (including files larger than 4 GiB such as ISO images or videos), I want exact 64-bit file sizes to remain completely accurate after metadata compaction and mmap hot-swap, so that large-file search and Treemap totals never overflow or truncate.
6. As a user viewing search results whose files were just modified on disk, I want viewport hydration (`hydratePaths`) to immediately update displayed size, mtime, verified/failed status, or hide deleted (`ENOENT`) entries even when the base metadata is read-only mmapped, so that live accuracy is preserved.
7. As a user triggering a second or incremental rescan after idle residency, I want unchanged directories to still be pruned accurately using persisted directory timestamps even though `dir_metas` was freed from RAM, so that incremental scans stay just as fast.
8. As a user typing 1–2 common letters (e.g. `a`, `e`, `in`) in the search bar or Quick Search, I want the engine to automatically choose the faster direct-scan path when the query is too broad for unique-name pre-filtering, so that keystroke latency stays low.
9. As a user searching with pinyin, polyphonic characters, Chinese keywords, multi-word queries, or `size:` / `dm:` / `ext:` filters, I want all matching, highlighting, ranking, and similar-result fallback behaviors to remain 100% identical to V4.
10. As a user upgrading from an existing V4 snapshot on disk, I want SnapFind to detect the format upgrade cleanly, discard old V4 files without crashing or leaving stray files behind, and rebuild smoothly.
11. As a user whose metadata file on disk is truncated or corrupted, I want the engine to safely reject the corrupted file without panicking or causing undefined behavior, and fall back cleanly to a fresh scan.
12. As a user expanding a large folder in the Directory Scope sheet, I want listing subdirectories to run asynchronously in a single `read_dir` pass, so that the UI stays responsive and does not double-read the filesystem.
13. As a user expanding an unreadable or deleted folder in the Directory Scope sheet, I want the error to be reported reliably as a read failure (not silently treated as an empty directory), with no race between probe and listing.
14. As a user closing or switching scopes while a scan, calibration, or mmap metadata swap is in flight, I want concurrent searches, Treemap renders, and hydration calls to never observe torn metadata, out-of-bounds indices, or `SIGBUS`.

---

## Implementation Decisions

### 1. 目录树单次 `read_dir` 异步列举
- 在目录树模块提供返回 `io::Result<Vec<DirNode>>` 的单次读取入口 `try_list_subdirs`：先打开目录句柄一次，直接迭代并维护有界最大堆（上界 `limit + 1`）；若目录不可读直接向上返回 `io::Error`，不再先探测再二次 `read_dir`。
- 原同步入口与异步 `AsyncTask` 入口均直接调用 `try_list_subdirs`，保持既有的路径合法性校验、排除名单上限校验与 `guard_panic` 保护。

### 2. `trimMemory` 闲置缓存全量清扫
- 扩展引擎级 `trim_memory()` 语义，使其在后台/托盘闲置与落盘热切换后执行完整的内存瘦身：
  - 对当前只读命名空间映射（`.ro`）与只读元数据映射（`.meta`，若已映射）调用 `MADV_DONTNEED`；
  - 清空 `narrow_cache`（释放可能含数十万 `u32` 的收窄命中集）；
  - 清空 `treemap_cache`（释放空间分布聚合树缓存）；
  - 在落盘完成且非校准活跃期释放 `dir_metas` 内存（见决策 3）。
- 保证清理操作线程安全且幂等：下一次搜索或切换到空间分布时按需重建缓存，对上层调用方完全透明。

### 3. `dir_metas` 按需释放与增量扫描按需加载
- 将索引存储中的目录时间戳表改为可选持有（`RwLock<Option<Arc<Vec<DirMeta>>>>` 或等价不可变切换状态）：
  - 扫描与校准进行期间，内存中持有 `dir_metas` 供阶段一/阶段二写入与落盘；
  - 快照落盘完成后，常驻索引释放 `dir_metas` 堆引用（降为 `None`），立省 ~2.4 MB 匿名堆；
  - 下一次增量扫描启动时，若内存 `dir_metas` 为 `None`，则从磁盘当前匹配的 `.meta` 文件按需读取目录时间戳段用于目录剪枝；若读取失败或配置指纹不匹配则安全退化为不剪枝（全量校验），绝不漏检变更。

### 4. 元数据 4B 紧致化 + 校准后只读 `mmap`（V5 元数据存储）
- **双态元数据后端（`MetaStore`）**：取代原先始终常驻堆内存的 `Arc<Vec<MetaCell>>`，统一提供无锁/低开销的 `load(idx) -> (u64, i64)`、`is_verified(idx, gen)`、`is_failed(idx, gen)`、`is_ever_verified(idx)`、`store(idx, size, mtime, gen)`、`mark_failed(idx, gen)` 语义：
  - **可变态（`Mutable`）**：仅在扫描与阶段二元数据校准期间使用，保持并发无锁写入能力（`MetaCell` 或紧凑原子格），支持校准线程与视口水合并发写入。
  - **只读映射态（`Mapped`）**：阶段二校准完成并落盘 `.meta` 文件后，经 O(N) 边界校验打开只读 `MmapGuard`，原子热切换为 `Mapped` 后端并立即 `drop` 掉旧的 `Mutable` 堆数组（释放 ~19.2 MB 匿名堆）。
- **4B 文件大小编码 + 大文件溢出表（借鉴 Arke）**：
  - `.meta` 文件中采用 8 字节对齐平坦段：
    - `sizes_u32`: 每条 4 字节；值 `< u32::MAX` 直接表示字节数；值 `== u32::MAX`（哨兵）表示该文件 ≥ `4 GiB - 1`，真实 64 位大小在有序溢出表 `big_ids: [u32]` + `big_sizes: [u64]` 中通过二分查找 O(log B) 取得（典型桌面盘 B 仅数百条，体积仅几 KB）；
    - `mtimes_u32`: 每条 4 字节（Unix 秒，覆盖 1970~2106 年）；
    - `flags_u8`: 每条 1 字节（记录 `ever_verified` / `failed` 状态位，对齐至 8 字节边界）；
    - `dir_metas` 段：供增量扫描按需读取，常驻期间无需映射入热集；
    - 尾部 Trailer 校验魔数、格式版本、绑定的 `ro_id` 与总字节数。
- **运行期热补丁层（`MetaPatch`）**：
  - 在 `Mapped` 态下，若运行期发生视口水合（`hydratePaths` 发现文件大小/修改时间变化或 stat 失败），写入轻量的 `RwLock<FxHashMap<u32, PatchedMeta>>`（仅存被水合修改过的极少数条目，常态为空表或几十条），读取时当 patch 表为空直接 O(1) 零锁或单次原子标志跳过直读 `mmap`；
  - 退后台 `flushSnapshot` 时若 patch 表非空，将合并后的结果重写 `.meta` 并切换新映射、清空 patch 表。
- **格式版本与升级策略**：
  - 将元数据侧车格式升级至新版本标识（`FSM5` / `FORMAT_VERSION = 5` 或独立侧车版本），保留 `.ro` 只读段格式与 `ro_id` 绑定校验；
  - 旧版 V4 侧车或损坏文件在打开校验阶段被安全拒绝（0 `unsafe` 越界、0 panic），自动清理并平滑重建。
- **状态转换形状（原型契约）**：
  ```text
  [Scan Phase 1 Commit]
      -> IndexStore(ro=Owned, metas=Mutable, dir_metas=Some)
  [Phase 1 Snapshot Save]
      -> IndexStore(ro=Mapped(.ro), metas=Mutable, dir_metas=Some) + drop(Owned ro) + trim(.ro)
  [Phase 2 Calibration Done & Meta Save]
      -> IndexStore(ro=Mapped(.ro), metas=Mapped(.meta) + empty Patch, dir_metas=None)
      -> drop(Mutable metas + dir_metas) + trim(.ro + .meta)
  [Runtime Hydrate in Mapped State]
      -> upsert into MetaPatch (has_patch atomic flag = true)
  [Idle / Background Trim]
      -> clear(narrow_cache, treemap_cache) + advise_dontneed(.ro, .meta)
  [Next Incremental Scan]
      -> load dir_metas on demand from .meta -> prune -> commit new gen
  ```

### 5. 短词自适应跳过唯一名第一遍（`first_pass_pays`）
- 在主索引查询路径中引入自适应前置判断：
  - 当查询仅包含短词项（每个词项有效字符数 ≤ 2）且未命中收窄缓存（`within` 为 `None`）时，在唯一名池中按固定步长均匀采样最多 4096 个唯一名，测试字符掩码（含拼音掩码）的通过比例；
  - 若通过比例 ≥ 50%（即 `passed * 16 >= sampled * 8`），说明唯一名第一遍剪枝收益低于回查开销，直接跳过唯一名预匹配表构造，改为直接逐条扫描条目；
  - 若通过比例 < 50%，或存在长度 > 2 的词项，继续走原有的唯一名第一遍（每个重复文件名只匹配一次）。
- 严格保证语义等价：无论是否跳过第一遍，命中集合、高亮区间、排序结果、拼音匹配、大小写/驼峰加分和取消行为均完全一致。

### 6. 对外 N-API 与 ArkTS 契约不变
- 本规格不新增也不破坏任何 N-API 导出签名与 TypeScript 类型定义（所有 64 位字节数仍以十进制 `string` 跨 N-API）；
- 现有 `trimMemory()`、`flushSnapshot()`、`hydratePaths()`、`listSubdirsAsync()`、`searchAsync()` 与 `computeTreemap()` 对上层完全透明。

---

## Testing Decisions

测试遵循**只测外部可观察行为、优先使用最高层既有接缝**的原则，不针对内部私有辅助函数写脆弱断言：

1. **核心测试接缝（Seams）**：
   - **接缝 A — `SearchEngine` 公共 API（最高层集成接缝）**：覆盖扫描 → 校准 → 落盘热切换 → `trim_memory()` → 再次搜索/排序/Treemap/视口水合/增量重扫的完整端到端生命周期。
   - **接缝 B — `snapshot` 持久化读写边界**：覆盖 V5 `.meta` 落盘与只读 `mmap` 恢复、大文件（`>= 4 GiB` / `u32::MAX` 边界）精确还原、截断/字节篡改/版本不匹配安全拒绝且零 panic、旧文件清理与 `dir_metas` 按需加载。
   - **接缝 C — `query` 搜索边界**：覆盖短词自适应跳过路径与唯一名第一遍路径的**结果等价性断言**（同一索引、同一短词查询在强制开/关第一遍下返回完全一致的命中与顺序），以及拼音/过滤/排序回归。
   - **接缝 D — `tree` / `napi_api` 目录列举边界**：覆盖 `try_list_subdirs` 正常列举、limit 截断、排除标记、不可读/不存在路径返回 `Err`（不静默返回空数组）。
2. **既有测试先例**：
   - 沿用现有 Rust 单元测试套（`engine::tests`、`snapshot::tests`、`query::tests`、`tree::tests`、`napi_api::tests`）的 `temp_root` 沙箱目录与字节破坏扫描测试模式；
   - 沿用仓库全量 7 阶段门禁（`node tools/verify-all.mjs --native`），强制校验 Rust 单测、0 warning、双 ABI `.so`、domain-guard、四向 N-API 契约与 HAP / `ohosTest` 编译。

---

## Out of Scope

- **不重构 `.ro` 的父目录存储为 8 字节 `Node` 父子指针树**：当前 `.ro` 已全部位于可回收只读 `mmap`，且 `dir_arena` + CSR 支撑了 `in:` 路径过滤与目录前缀比较；将 `CompactEntry` 16B 改 8B 属于下一代（V6）存储格式大改，不在本规格范围内。
- **不引入内容全文搜索（`content:`）**：SnapFind 专注毫秒级文件名与空间分布搜索。
- **不新增冷启动 `Readahead` 后台预读线程**：当前打开 `.ro` 时的 O(N) 安全校验已天然完成顺序页预热，另起预读线程收益有限且增加线程复杂度。
- **不改动 ArkTS UI 样式、交互或 N-API 公开接口签名**。

---

## Further Notes

- **分阶段实施与评审建议**：
  - **阶段 1（低风险快赢）**：实现 `try_list_subdirs` 单次读取 + `trim_memory()` 缓存清扫 + `first_pass_pays` 短词自适应跳过，先跑一次独立 Review 与验证；
  - **阶段 2（V5 元数据只读 `mmap` 与 `dir_metas` 释放）**：实现 `MetaStore`（`Mutable` / `Mapped` + `MetaPatch`）、4B `u32` + `big_sizes` 溢出表、`.meta` V5 持久化与校准后热切换、增量扫描按需加载 `dir_metas`，完成后跑独立 Review 与 `--native` 全量门禁。
- **真机验收重点**：在 120 万文件真机上观察「首次扫描完成落盘后」以及「关闭主窗进托盘闲置 15 秒后」的进程 RSS 变化，验证匿名堆是否显著回落，并抽查 4 GiB 以上大文件排序/详情显示、视口水合及二次增量扫描剪枝速度。
