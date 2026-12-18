# SPEC-MEMORY-CEILING-V6：零拷贝增量探针、搜索热冷懒读与前台空闲页回收

> 状态：Draft（待确认测试接缝与范围后实施）  
> 目标版本：V6 索引存储与内存封顶架构（向后兼容自动重建旧版快照）  
> 前置规格：`SPEC-LOW-MEM-RESIDENT-V5.md`、`SPEC-MMAP-INDEX-V4.md`、`SPEC-QUICK-LAUNCHER.md`、`SPEC-SEARCH-V2.md`

---

## Problem Statement

在 120 万本地文件规模下，尽管 V5 已将退后台/托盘闲置内存压低至约 100–110 MB（接近 HarmonyOS ArkUI V2 框架底噪），用户在前台日常使用中仍会观察到两个明显违背“轻量工具”直觉的内存现象：

1. **唤醒瞬时飙峰（+150 MB 持续约 2 秒）**：间隔 60 秒后唤起全局快速搜索浮窗或切回主窗口时，按需静默增量刷新会直接启动全量增量构建器；即使磁盘上 0 个文件发生变化（或仅改动了几个文件），引擎仍会在堆上新建并拷贝 120 万条目的完整命名空间再丢弃，导致进程 RSS 在 2 秒内从 ~100 MB 飙升至 ~260 MB 后才回落。
2. **前台搜索即飙升 +150–165 MB 且停手后永不回落**：只要在快搜或主窗输入任意搜索词，进程 RSS 就会从 ~110 MB 跃升至 ~260–275 MB 并在整个前台驻留期间居高不下，原因有三：
   - 唯一名评估热路径在字符掩码预过滤之前就急切读取了小写名字节池与拼音字节池，导致 100% 的字符串池在第一下击键时被一次性缺页映射进 RSS；
   - 拼音字符掩码藏在庞大的拼音字节池内部，搜索拼音时仍被迫随机踩穿整个 ~40 MB 拼音字节池；
   - 前台搜索结束后从不对只读 `mmap` 干净页执行卸页回收，内核会将已踩中的百兆级只读文件页持续计入进程 RSS，直到窗口完全隐藏。

---

## Solution

建立面向百万级文件桌面搜索的**三层联动内存封顶架构**，在不引入臃肿倒排索引、不牺牲任何搜索精度（拼音/多音字/子串/模糊/语法）与冷启动速度的前提下，将唤醒峰值、搜索瞬间峰值与前台静止内存一次性压至物理下限：

1. **零拷贝目录探针 + 轻量 Overlay 增量补丁**：
   - 增量刷新先以极低开销遍历目录时间戳（仅按需读取 `.meta` 中的目录时间戳段，完全不触碰百兆级 `.ro` 只读命名空间）；
   - 0 个目录变动直接返回（零堆分配、零 `.ro` 缺页、耗时百毫秒级）；
   - 少量目录变动（≤ 32 个目录，覆盖绝大多数日常下载/保存/改名）直接复用已有 Overlay 精准局部刷新，不重建主索引、不重写 `.ro`；
   - 仅当变动规模超过阈值、遇到不可剪枝根错误或 Overlay 累积达上限时，才回落到完整的全量增量重建。
2. **V6 热冷分离只读布局 + 严格四级懒读 + 1-bit 位图**：
   - 将拼音字符掩码从庞大的拼音字节池抽离为独立的紧致定长段（4B/唯一名），保持 `UniqueName` 16B 缓存行对齐，同时净磁盘体积几乎零增长；
   - 重写搜索热路径为严格懒读链：先判字符掩码再按需读小写名字节切片（跳过无效 UTF-8 重复校验），仅在允许拼音且字面未命中且拼音掩码通过时才读取拼音字节池，原始名池与目录路径池仅在最终 Top-K 结果拼装时读取；
   - 唯一名命中表由字节数组压为 1-bit 位图（内存缩小 8 倍，常驻 L2 缓存），收窄缓存改为零拷贝移交。
3. **前台空闲轻回收（依靠 OS Page Cache 保速）**：
   - 新增前台级轻回收能力，仅对只读 `.ro`/`.meta` 映射执行 `MADV_DONTNEED` 并归还分配器空闲页，**保留**收窄缓存与空间分布聚合树；
   - 主窗与快搜在搜索落定且空闲 3 秒后自动触发轻回收，使前台静止 RSS 迅速回落至 ~105–115 MB；由于文件页仍热留在系统内核 Page Cache 中，下一次搜索仅走微秒级软缺页，零磁盘 I/O、体感无延迟。

---

## User Stories

1. As a user with 1.2 million indexed files waking up Quick Search after 60 seconds when no files changed on disk, I want the silent incremental refresh to finish with virtually zero RAM spike, so that memory stays flat around the ~100–110 MB shell baseline instead of spiking to 260 MB.
2. As a user who just saved or downloaded a few files and then wakes up Quick Search or returns to the main window after 60 seconds, I want those newly added, renamed, or deleted files to appear immediately via lightweight directory patching without triggering a 1.2M-entry heap rebuild or rewriting the snapshot file.
3. As a user who creates a new nested folder (e.g., `Documents/new_proj/sub/report.pdf`) between refreshes, I want the lightweight directory probe to detect and index the newly created nested subtree (or fall back to full incremental rebuild if it exceeds the small-change threshold), so that no new files are ever missed.
4. As a user who deletes or renames an entire folder containing many files between refreshes, I want the lightweight directory patch to hide the removed subtree from search and Treemap immediately, so that stale entries never linger.
5. As a user who performs a bulk operation (such as extracting a large archive or running `npm install`, touching > 32 directories), I want the engine to seamlessly fall back from lightweight patching to full incremental rebuild and snapshot compaction, so that both index completeness and query performance stay optimal.
6. As a user whose Overlay accumulates many small patches over a long workday, I want the engine to automatically compact via full incremental rebuild once the Overlay reaches a bounded cap, so that runtime overlay memory never grows unbounded.
7. As a user searching with Chinese characters, numbers, file extensions, or `'exact` literal mode, I want the engine to touch zero bytes of the pinyin pool and zero bytes of the pinyin mask array, so that search peak RSS is minimized and query latency is faster.
8. As a user searching with pinyin or initials (e.g., `baogao`, `bg`, `yinxing`), I want the engine to filter out > 90% of non-matching Chinese filenames using the compact pinyin mask array before touching the pinyin pool, so that pinyin search peak RSS drops dramatically while preserving 100% identical polyphonic and syllable-boundary matching.
9. As a user searching with multi-character keywords (e.g., `report`, `spec_174266`), I want the character mask to reject non-matching filenames before reading the lowercase name pool, so that 90%+ of lowercase name pages are never faulted into process RSS.
10. As a user typing queries with type filters or directory filters (e.g., `type:图片`, `in:Documents`), I want cheap in-memory entry filters to reject non-matching entries before reading metadata or name pools, so that irrelevant pages stay unmapped.
11. As a user keeping the main window or Quick Search open in the foreground after finishing a search, I want RSS to automatically drop back near the ~105–115 MB baseline after 3 seconds of inactivity, so that the foreground window does not hold ~150 MB of idle read-only pages forever.
12. As a user resuming typing after foreground idle reclaim, I want incremental narrowing (`narrow_cache`) and OS Page Cache to remain intact so that the next keystroke feels instantaneous with no perceptible stutter.
13. As a user viewing the Treemap workspace while foreground idle reclaim runs, I want the Treemap aggregation tree cache to stay intact while viewing Treemap, so that zooming and drilling never trigger unnecessary recomputation.
14. As a user upgrading from a V4/V5 snapshot on disk, I want the engine to cleanly detect the V6 format upgrade, remove obsolete `.ro` / `.meta` snapshot files, and rebuild once without errors or stray disk files.
15. As a user whose V6 snapshot file on disk is truncated or corrupted, I want the engine to safely reject it without panicking or undefined behavior and fall back to a clean scan.
16. As a user running concurrent searches on main window and Quick Search while foreground idle reclaim or incremental probing runs, I want zero crashes, zero `SIGBUS`, and 100% identical search results, highlighting, sorting, and Treemap totals.

---

## Implementation Decisions

### 1. 零拷贝目录探针与轻量 Overlay 增量补丁（Layer 1）
- **集成在现有增量扫描入口内（零新增对外扫描 API）**：当增量扫描满足「非强制全量 + 已有非空常驻索引 + 配置指纹与快照一致 + `!has_walk_degraded()`（必须在 `begin_generation()` 清零前检查）+ 当前 Overlay 条目数低于上限（`512`）+ 能拿到旧目录时间戳」时，先执行轻量目录探针，再决定是否需要进入 `IndexBuilder` 重建。
- **零 `.ro` 缺页的平坦目录探针**：
  - **禁止复用 `docs_in_dir` 树遍历**（否则单次 0 变动探针就会踩入 25–50 MB 的 `entries` / `dir_docs` / 字符串池）；
  - 直接顺序遍历紧凑的 `0..dir_count` 目录表（仅 `dir_arena` + `dir_str_offsets` ≈ 1–2 MB）与按需读取的 `prev_dir_metas`（~300 KB），外加 Overlay 中新出现目录与引擎内轻量 `probe_dir_metas` 表；
  - 对每个目录单次 `open + fstat` 比对 `(mtime, ctime)`（优先比对 `probe_dir_metas`，再回退 `prev_dir_metas`）；
  - **探针不套用 7 天 `HOT_DIR_WINDOW_SECS` 规则**（避免活跃机器几乎总超过 32 个目录而使 0 变动快路径永久失效；文件原地修改由既有视口水合兜底）；
  - 当索引已完成校准且 `failed_count == 0` 时，不逐条检查 `dir_all_files_ever_verified`（零 `.meta` 标志位缺页）；
  - 命中 `(mtime, ctime)` 一致且超出 `racy-git` 2 秒保护窗的目录直接跳过；未匹配目录记入 `changed_dirs`。
- **三路分流与严格预算上限**：
  - **0 变动**：不调用 `on_namespace_done` / `on_calibration_done`（保持 `prune_baseline_hash` 与现有 `Overlay` 完好），显式释放冷启动可能驻留的 `prev_store.dir_metas` 堆引用，立即结束本代扫描（0 堆拷贝、0 `.ro` 缺页、耗时 < 100 ms）；
  - **小变动（`changed_dirs <= 32` 且含新发现嵌套子目录总数 ≤ 32）**：
    - 递归探测变动目录下新出现的子目录（服从排除规则与最大深度上限），在提交 Overlay **之前**同时校验 `overlay_total_len + new_delta <= 512`（防止单个目录突然新增数千文件撑爆 Overlay）；
    - 在持有配置读锁且复核 `!is_stale()` 的前提下原子应用 Overlay 局部刷新，同步将变动目录的新 `(mtime, ctime)` 写入引擎轻量的 `probe_dir_metas`（避免下一次 60 秒探针无限重复命同一个目录）；
    - 实际有增删改时清空 `treemap_cache` / `narrow_cache` 并推进 `revision`，随后释放临时 `dir_metas` 并结束本代扫描（不重建主索引、不重写 `.ro`）；
  - **大变动（超 32 目录、单次增量后 Overlay 超 512 条、或遇根级权限错误）**：立即中止探针，无缝回落到既有的 `IndexBuilder` 全量增量扫描并在落盘后清空 `Overlay` 与 `probe_dir_metas`。
- **前端 0 变动零重查配合**：主窗 `observeStatus` 在 `wasScanning && !scanning && !calibrating && !namesChanged && hits.length > 0`（且非配置变更/用户重放窗口）时，跳过冗余的后台 `doSearch(false)`，防止 0 变动探针刚结束就被主窗一次多余重查重新把 `.ro` 踩进 RSS。

### 2. V6 只读命名空间热冷分离与元数据单列懒读（Layer 2A）
- **独立 `pinyin_masks` 只读段（V6 第 11 段）**：
  - `.ro` 格式升级至 V6（新魔数/尾部魔数与版本标识，段数由 10 增至 11），新增 8 字节对齐只读段 `pinyin_masks: RoSlice<u32>`（长度等于 `unique_names.len()`，纯 ASCII 无汉字唯一名为 `0`）；
  - `pinyin_arena` 中每条记录移除原先头部的 4 字节 `pinyin_mask`，仅保留 `count: u8` + 拼写文本与音节边界位图；
  - `UniqueName` 保持 16 字节不变（严格 4 条/64B CPU 缓存行），磁盘总体积与 V4/V5 基本持平；
  - **同步升级 Manifest 魔数/版本并在清理阶段显式删除旧版 `index.v4.*` 遗留文件**，确保从 V4/V5 升级时立即清掉旧 150 MB 快照文件、零磁盘泄漏。
- **元数据单列懒读（`load_mtime` / `load_size`）**：
  - 为 `MetaStore` 新增单列读取方法 `load_mtime(idx) -> i64` 与 `load_size(idx) -> u64`，在 `MappedMeta` 后端仅访问对应的 `mtimes_u32` 或 `sizes_u32` 单数组；
  - 默认按修改时间排序（含主窗默认空查询）与按大小排序不再白白缺页另一列 4.8 MB 只读页。

### 3. 搜索热路径彻底懒读与临时堆极致压缩（Layer 2B）
- **严格四级懒读过滤链**：
  - 唯一名评估先只读取 `UniqueName.char_mask`；
  - **`SearchMode::SimilarOnly` 先判 `mask_ok` 短路**：在相似兜底模式下，若任一词项连 `char_mask` 都未通过则直接返回不匹配，绝不在 `mask_ok == false` 时先去评估精确匹配从而白踩 `lower_arena` / `pinyin_*`；
  - **仅当 `(n_mask & pt.mask) == pt.mask` 时**才读取 `lower_arena` 字节切片（新增无重复 UTF-8 校验的内部只读字节视图，热循环直接喂给 `TokenMatcher`）；
  - **仅当 `pt.can_pinyin` 为真且字面未命中时**才读取 `pinyin_masks[name_id]`（同样修复短词采样 `first_pass_pays`：若全部词项均不可拼音则不触碰 `pinyin_masks`）；
  - **仅当 `(p_mask & pt.mask) == pt.mask` 时**才读取 `pinyin_arena` 遍历拼写与音节边界。
- **条目过滤顺序优化**：`pass_entry_filters` 严格按开销从低到高短路：`kind`/目录掩码 → `.meta`（仅当查询含 `size:`/`dm:` 条件时按单列读取） → `ext:` 后缀匹配（仅当查询含扩展名条件时才碰 `lower_arena`）。
- **1-bit 唯一名命中位图**：将 `NameMatchTable::Dense` 从每唯一名 1 字节的 `Vec<NameMatchMeta>` 改为每唯一名 1 bit 的紧致 `Vec<u64>` 位图；并行扫描按 64 的整数倍切分唯一名区间，各线程写入互不重叠的 `u64` 字，零锁零原子竞争，内存缩小 8 倍。
- **收窄缓存零拷贝**：查询结束后将 `matched_ids` 通过所有权移交（`take()`）存入 `narrow_cache`，消除二次 `Vec<u32>` 克隆。

### 4. 前台空闲轻回收与跨窗并发护栏（Layer 3）
- **分层回收接口**：
  - 保留既有 `trimMemory()`：退后台/隐藏 3 秒后调用，完整清空 `narrow_cache`、`treemap_cache`、执行 `.ro`/`.meta` 的 `MADV_DONTNEED` 并归还分配器空闲页；
  - 新增 `trimMmapPages()`（跨 N-API 零参数方法，同步更新四向契约）：仅对 `.ro`/`.meta` 的 `MmapGuard` 执行 `MADV_DONTNEED` 并归还分配器空闲页，**保留** `narrow_cache` 与 `treemap_cache`。
- **跨窗活跃读者护栏（防 TLB 抖动）**：
  - 引擎维护 RAII `active_readers: AtomicUsize`（在 `search_with_seq_lane` 与 `compute_treemap` 执行期间递增/递减）；
  - `trim_mmap_pages()` 若检测到 `active_readers > 0`（例如主窗 3 秒空闲定时器触发时快搜正在搜索，或空间分布正在重算），直接安全跳过本次卸页，由活跃窗口自己的 3 秒空闲定时器在完成后兜底回收。
- **前台空闲调度**：
  - 主工作台 ViewModel 与快搜 ViewModel 各自维护一个 3 秒防抖定时器（`FOREGROUND_TRIM_DELAY_MS = 3000`）；
  - 每次搜索落定后重置该定时器；定时器触发时若当前无待防抖查询、无在途搜索、无扫描/校准（主窗），则调用 `trimMmapPages()`；
  - 任意新输入、筛选、排序、窗口隐藏或组件销毁时立即取消定时器，避免与后台 `scheduleIdleTrim()` 竞态。

---

## Testing Decisions

### 测试接缝（Seams）
坚持在**最高层、最少数量**的既有接缝上验证外部行为，不测试私有实现细节：
1. **Rust 引擎公共接口接缝（`SearchEngine` + `snapshot` + `query` 单元测试）**：
   - 验证目录探针的 4 条核心路径：0 变动（revision 不变、零重建）、小变动（增/删/改/嵌套新子目录/删非空子目录后搜索与 Treemap 立即反映最新状态）、大变动超阈值回落全量增量、Overlay 满载触发压实重建；
   - 验证 V6 快照读写往返、旧版 V4/V5 自动拒绝清理、截断/损坏文件安全拒绝零 panic；
   - 验证懒读路径与 1-bit 位图在全量/并行/收窄/相似/拼音/多音字/大小写/空查询下与原有语义 100% 等价；
   - 验证 `trim_mmap_pages()` 不破坏 `narrow_cache` 与 `treemap_cache`，且调用后立即再搜结果完全一致。
2. **N-API 四向静态契约接缝（`tools/contract-check.mjs`）**：
   - 验证新增 `trimMmapPages()` 在 Rust、原生类型声明、应用类型声明与桥接层四处严格一致。
3. **ArkTS 领域/编译门禁接缝（`tools/verify-all.mjs`）**：
   - 全量跑通 Rust 单测 + 0 warning + 交叉编译 `.so` + 新鲜度校验 + `domain-guard` + 契约检查 + HAP/ohosTest 编译。
4. **真机/模拟器 RSS 实测验收**：
   - 在 120 万文件语料下实测 4 组 RSS：唤醒无变动峰值、唤醒少量变动峰值、搜索瞬间峰值、前台停手 3 秒回落值。

---

## Out of Scope

- 不引入倒排索引 / Trigram 索引（避免磁盘快照翻倍、扫描变慢及破坏中文拼音/多音字/任意子串匹配语义）。
- 不修改 HarmonyOS ArkUI V2 框架本身约 100 MB 的基础常驻内存（系统壳基线不可由应用层 Rust 引擎消除）。
- 不调整阶段二元数据校准调度优先级或引入后台常驻 `inotify` 监听。

---

## Further Notes

- **为何本规格即为当前架构的物理封顶**：在不建倒排索引的前提下，120 万条目的定长扫描热表（`entries` ~19.2 MB + `unique_names` ~9.6 MB + 拼音查询时的 `pinyin_masks` ~2.4 MB）合计约 **31 MB** 是物理下限；叠加三层方案后，唤醒峰值接近 **+0 MB**、搜索瞬间峰值压至 **+30–50 MB**（总 RSS ~135–155 MB）、前台停手 3 秒自动回落至 **~105–115 MB**，兼顾极限低内存、更快搜索与 100% 稳定性。
- 本规格改动了 Rust 引擎与 N-API 导出（`trimMmapPages`），实施后必须通过 `node tools/verify-all.mjs --native` 重新交叉编译 `arm64-v8a` 与 `x86_64` 原生库并全量过门禁。
