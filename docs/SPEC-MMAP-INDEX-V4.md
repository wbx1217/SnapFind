# SPEC-MMAP-INDEX-V4：零拷贝只读 `mmap` 索引与双文件持久化规格说明书

> 状态：`ready-for-agent`  
> 目标形态：HarmonyOS PC / 2in1（Rust N-API 引擎 + ArkTS 生命周期协同）  
> 前置依赖：方案 A 紧致内存布局（16B `MetaCell` + 扁平 `dir_arena` + 有序 `dir_sorted_ids`）已完成  

---

## Problem Statement

在 120 万文件规模下，即便完成方案 A 的紧致堆布局，只读命名空间数据（目录池、唯一名池、小写/原始/拼音字节池、条目数组、CSR 索引，合计约 70~80 MB）仍长期驻留在 Rust 匿名堆内存中。随着「闪搜」接入全局快速启动器与系统托盘后台常驻，即使应用闲置在托盘中，这些匿名堆页也无法被操作系统按文件页回收；且每次冷启动仍需将整份快照解压并重新拷贝进堆，耗时约 200ms 且产生瞬时双倍内存峰值。

---

## Solution

将索引存储升级为 **V4 双文件零拷贝 `mmap` 混合架构**：

- **读写分离的双文件落盘**：
  - **只读命名空间文件（`index.v4.<gen>.ro`）**：按 8 字节对齐的平坦只读段存放全部不可变命名空间数据，启动时通过只读 `mmap` 零拷贝映射为内存切片，**完全不拷贝进 Rust 堆**，冷启动加载降至 **< 5ms**。
  - **可变元数据侧车文件（`index.v4.meta`）**：仅存放与当前代次匹配的 `metas`（size/mtime/校验标志）与 `dir_metas`（目录时间戳），加载进堆供后台 `fstatat` 校准与视口水合无锁原子更新；退后台或校准完成时只轻量重写侧车文件，绝不反复重写 70MB 只读段。
- **首次扫描与热切换无缝衔接**：
  - 首次无落盘文件或配置变更重扫时，照常在内存以 `Owned` 态构建索引，命名空间提交后立刻可搜；随后后台异步写出 `index.v4.<gen>.ro`，落盘完成后**原子热切换**为 `Mapped` 只读映射并立即释放 `Owned` 堆内存。
  - 每次新代次采用独立带代号文件名（`index.v4.<gen>.ro`）+ 原子切换清单指针，旧只读文件待全部在途查询释放 `Arc` 后自动清理，从根本上杜绝原地覆盖活跃 `mmap` 引发的 `SIGBUS` 崩溃。
- **托盘闲置主动降内存**：
  - 应用退居后台或隐藏至托盘时，主动对只读映射区调用 `madvise(MADV_DONTNEED)` 提示内核立即回收干净文件页，显著压低后台常驻 RSS；再次按热键唤起搜索时由操作系统从 SSD 按需换入，首次查询约 20~40ms，后续恢复 < 5ms。

---

## User Stories

### 冷启动秒开与零拷贝映射
1. 作为管理 120 万文件的重度用户，我希望冷启动闪搜时无需把 70MB 索引解压拷贝进堆内存，而是在几毫秒内通过只读 `mmap` 直接可用。
2. 作为用户，我希望冷启动加载只读 `mmap` 文件时不触发全盘 CRC32 顺序读取，避免把所有 70MB 页面强行拉进物理内存导致冷启动变慢与内存虚高。
3. 作为用户，我希望当磁盘上的 V4 索引文件因异常断电发生截断、对齐错误或版本不匹配时，应用能静默忽略损坏文件并自动退回重新扫描，绝不崩溃或产生非法内存访问。
4. 作为从旧版 V3 快照升级的用户，我希望升级后应用自动忽略旧 V3 快照、完成一次扫描重建 V4，并自动清理旧 V3 文件不残留磁盘垃圾。

### 首次扫描与无感热切换
5. 作为首次安装尚无落盘文件的用户，我希望在扫描命名空间期间和命名空间刚提交时即可立刻搜索，无需等待 `mmap` 文件写盘结束。
6. 作为用户，我希望首次扫描命名空间提交后，后台自动把只读命名空间落盘为 V4 文件并无感热切换为 `mmap` 映射，立即把约 70MB 堆内存归还系统，且切换期间正在进行的搜索与空间分布视图完全不中断、不闪烁。
7. 作为用户，我希望当新一次扫描产出新一代只读文件时，正在读取旧代 `mmap` 的在途查询绝不会因为文件被覆盖或截断而触发 `SIGBUS` 崩溃。
8. 作为用户，我希望旧代只读文件在所有在途引用释放后自动从磁盘删除，防止长期使用后缓存目录堆积多个 70MB 历史文件。

### 轻量元数据侧车与后台校准
9. 作为用户，我希望后台元数据校准（`fstatat`）与视口水合继续保持完全无锁的原子写回，绝不因引入 `mmap` 而产生写时复制缺页开销或损坏磁盘文件。
10. 作为用户，我希望退到后台或校准完成落盘时，仅重写轻量的元数据侧车文件（约 15~20MB），不再反复重写 70MB 的只读命名空间文件，降低 SSD 写入损耗与退后台耗时。
11. 作为用户，我希望当只读文件存在但元数据侧车文件缺失或代次指纹不匹配时，仍能零拷贝复用只读命名空间立即可搜，仅在后台补跑元数据校准而不必重新遍历目录。

### 托盘常驻低内存与跨平台安全
12. 作为把闪搜常驻系统托盘的桌面用户，我希望在主窗口隐藏到托盘且快速搜索窗未活跃时，引擎主动通知系统回收只读 `mmap` 物理页（`madvise(MADV_DONTNEED)`），让任务管理器中的后台常驻内存显著下降。
13. 作为用户，我希望闲置很久后按全局热键唤起快速搜索窗时，系统按需换页在几十毫秒内给出结果，且连续击键迅速恢复毫秒级响应。
14. 作为开发者，我希望 Windows 宿主机单元测试环境与 HarmonyOS ARM64/x86_64 目标平台共享同一套零拷贝切片抽象，确保 100% 逻辑可在本地 `cargo test` 下回归验证。

---

## Implementation Decisions

### 1. 存储后端抽象（`Owned` 与 `Mapped` 统一零拷贝视图）

将 `IndexStore` 中全部只读数组从直接持有 `Vec<T>` 重构为持有统一的只读切片容器（例如 `RoBytes` 与定长 POD 切片视图 `RoSlice<T>`）：

- **双态后端**：支持 `Owned(Vec<u8>)`（扫描构建中与回退路径）与 `Mapped(Arc<MmapGuard>)`（只读 `mmap` 映射文件），对外统一暴露 `as_slice(&self) -> &[T]`（O(1) 零开销，搜索热路径零分支退化）。
- **严格 `unsafe` 隔离**：所有 `#[repr(C)]` POD 切片强转（`CompactEntry`、`UniqueName`、`u32`）全部收敛在单一内部存储模块内，并由以下编译期与运行期不变量共同守护：
  - 编译期：`#[repr(C)]` + `assert!(align_of::<T>() <= 8)` + 精确 `size_of::<T>()` 静态断言；
  - 运行期：加载时强制校验每个段的起始偏移满足 `offset % align_of::<T>() == 0`、字节长度为 `size_of::<T>()` 整数倍、且所有 `offset + len <= file_len`。**打开时做 O(N) 结构与 UTF-8 校验**（任一失败 → `load` 返回空 → 重新扫描重建，不 panic/UB）：`dir_str_offsets` 单调且每段 UTF-8、`dir_offsets` 单调且端点合法、`dir_docs` 是合法排列且 `parent_id` 匹配/名称严格有序、`dir_sorted_ids` 在范围内且有序、唯一名 lower 切片在范围内且 UTF-8、`entries` 的 `parent_id`/`name_id` 在范围内且 `name_len` 一致、`orig_off` 切片在范围内且 UTF-8；`pinyin_arena` 每个 block 的 len/bitmap 边界合法且文本 UTF-8。`.ro` 格式不设 CRC，以结构校验兜底。
- **自动延迟清理守卫（`MmapGuard`）**：封装只读映射句柄与底层文件路径；当新代替换旧代时可标记旧文件为「待删除」，待最后一个 `Arc<MmapGuard>`（包括全部在途搜索线程）Drop 后先 `munmap` 再 `remove_file`，彻底消除 `SIGBUS` 与文件句柄泄漏。

### 2. V4 双文件二进制契约（只读段 + 元数据侧车 + 清单）

采用三者分离的原子文件协议，所有写入一律走「写 `.tmp` → `sync_data` → 原子 `rename`」：

```text
1. 只读命名空间文件: index.v4.<ro_id>.ro
   - Header (固定对齐头):
     magic ("FSR4"), format_version (4), endian_tag, ro_id (u64),
     config_hash (u64), entry_count (u32), dir_count (u32), unique_count (u32),
     section_table[10]: 各段 (offset: u64, byte_len: u64)（所有 offset 8B 对齐）
   - Sections (10 个只读扁平段，零压缩直接映射):
     dir_arena, dir_str_offsets, dir_sorted_ids, dir_offsets, dir_docs,
     unique_names, lower_arena, orig_arena, pinyin_arena, entries
     - pinyin_arena block 格式：`[pinyin_mask:u32][count:u8] ([len:u16][text bytes][boundary bitmap: ceil((len+1)/8) bytes])*`；bit i 表示字节偏移 i 是音节/汉字起点（ASCII 按字节 `i` 为起点）。匹配与高亮共用该边界位图，保证「音节边界起点的子串」语义（P3-11）。
     - 旧版（无 boundary bitmap）的 `.ro` 会在打开校验时被拒绝并在下次保存后重建；`FORMAT_VERSION` 保持 4。
   - Trailer (尾部哨兵):
     trailer_magic ("4RSF"), ro_id (u64), total_bytes (u64)

2. 元数据侧车文件: index.v4.meta
   - Header:
     magic ("FSM4"), format_version (4), ro_id (u64), saved_at_sec (i64),
     dir_count (u32), entry_count (u32)
   - Payload:
     dir_metas (dir_count × (mtime: i64, ctime: i64)),
     entry_metas (entry_count × (size: u64, mtime: u32, ever_verified: u8))
   - Trailer:
     trailer_magic ("4MSF"), ro_id (u64)

3. 活跃指针文件: index.v4.manifest
   - 极小原子文件（< 64B），记录当前生效的 ro_id (u64) 与 config_hash (u64)。
```

- **降级容错规则**：
  - `manifest` 缺失/损坏或 `.ro` 头部/对齐/尾部哨兵/内部结构校验失败 → 静默返回空索引并触发常规扫描。清理面严格限定为 SnapFind 自有命名：旧版 `filesearch-index.snap`、孤儿 `index.v4.<id>.ro`、以及 SnapFind 自有的临时文件名（`index.v4.<id>.ro.tmp.<pid>.<tok>` / `index.v4.meta.tmp.<pid>.<tok>` / `index.v4.manifest.tmp.<pid>.<tok>` 及旧版 `index.v4.<id>.tmp...` / `index.v4.tmp...`）；共享 `cacheDir` 中其他模块的 `*.tmp` 文件与目录一律不动（P2-39）。
  - `.ro` 合法但 `.meta` 缺失或 `ro_id` 不一致 → 照常零拷贝加载 `.ro`（所有条目以未校验零值 `MetaCell` 初始化），立即可搜，后台校准自动补齐并生成匹配的新 `.meta`。
  - 配置变更（`config_hash` 不一致）→ 按既有语义标记 `config_matches_snapshot = false`，避免目录剪枝误判，必要时过滤重建。

### 3. 首次扫描热切换与后台 `madvise` 内存回收

- **扫描后无缝热切换（`Owned → Mapped`）**：
  - 命名空间提交（`commit_namespace`）保持原有秒级发布节奏，发布 `Owned` `IndexStore`。
  - 随后在后台单线程将只读段写出为 `index.v4.<ro_id>.ro` + 更新 `manifest`，完成后用**同一份 `Arc<Vec<MetaCell>>` 与 `Arc<Vec<DirMeta>>`** 组装 `Mapped` 版 `IndexStore` 并原子替换前台 `Arc<IndexStore>`！
  - **关键设计**：将 `metas` 与 `dir_metas` 包装为 `Arc<Vec<MetaCell>>` / `Arc<Vec<DirMeta>>`，使 `Owned → Mapped` 热切换**零拷贝、不丢失校准线程正在并发写入的任何 `MetaCell` 进度**，同时立刻释放掉约 70MB 的 `Owned` 只读段堆内存。
- **后台闲置页回收（`trim_memory` N-API 接口）**：
  - 在 Rust N-API 侧新增轻量接口 `trimMemory()`（Unix/OHOS 下对当前活跃只读 `mmap` 调用 `libc::madvise(ptr, len, libc::MADV_DONTNEED)`；非 Unix 平台为安全 no-op）。
  - 在 ArkTS 侧接入生命周期：当主窗口隐藏到托盘或退居后台（`onBackground` / `hideMainToTray`）且快速搜索窗未显示时，延迟触发一次 `trimMemory()`（例如闲置 15 秒防抖，避免频繁切窗反复换页），立即释放干净文件页。
  - **保存/热切换后不立即 `trimMemory()`**：`write_snapshot` / `Owned → Mapped` 热切换完成后不再顺手丢弃 mmap 页，避免前台使用中下一次搜索/Treemap 重新缺页造成延迟尖峰；页回收只由显式后台/托盘闲置触发（P2-39）。

### 4. 分段实施与评审门禁

- **M1：存储抽象与 V4 二进制格式层**
  - 实现 `RoBytes` / `RoSlice<T>`、`MmapGuard`、`IndexStore` 读写分离（`Arc<Vec<MetaCell>>`）及 V4 `.ro` / `.meta` / `manifest` 编解码与严格边界校验。
  - **M1 评审门禁**：逐行审计全部 `unsafe` 块边界、对齐断言与 Drop 顺序；跑通 Rust 单测。
- **M2：热切换链路、孤儿文件清理与 `trimMemory` 集成**
  - 接入扫描后后台落盘 `Owned → Mapped` 零丢失热切换、退后台仅轻量写 `.meta` 侧车、旧 `.ro`/V3 文件清理、以及 `trimMemory` N-API 桥接与托盘闲置防抖调用。
  - **M2 评审门禁**：并发压测（搜索 + 校准 + 热切换并发不丢数据、无 `SIGBUS`）、`verify-all.sh --native` 全 7 关通过（Rust 单测 / 项目零 warning / 双 ABI 构建 / `.so` 新鲜度 / domain-guard / N-API 契约检查 + 负向自测 / HAP 构建）。

---

## Testing Decisions

### 什么是好测试
- **只测外部行为与安全不变量**：聚焦「写盘 → 映射加载 → 全部搜索/排序/拼音/目录查找/Treemap 结果与内存版完全一致」、「畸形/截断/错位文件绝不 panic 或 UB」、「并发校准期间热切换不丢失元数据更新」，不耦合内部私有辅助函数。
- **最高测试接缝**：全部核心行为均在 Rust `cargo test` 接缝上完成（无需真机即可 100% 覆盖文件格式、边界腐蚀、并发热切换与内存统计）。

### 待测模块与核心用例
1. **V4 编解码与零拷贝加载（Rust 单测）**
   - 完整往返：含中英文、多音字、大写/小写、多目录与已校验/未校验条目的 `IndexStore` 写出 `.ro` + `.meta` 后 `mmap` 加载，验证 `entries`/`dir_path`/`dir_id_of`/`unique_name_lower`/`unique_name_spellings`/`metas` 与原版逐项等价。
   - 故障与损坏容忍：截断文件、篡改 Header 魔数、篡改 Trailer 哨兵、越界段偏移、未对齐段偏移、内部引用越界（`dir_docs`/`dir_sorted_ids`/`name_id`/`parent_id` 等）、非 UTF-8 字符串、`pinyin_arena` 位图越界、`.meta` 缺失或 `ro_id` 不匹配 → 均安全降级不 panic；对损坏输入做中间字节变异测试，覆盖打开校验全部断言。
   - 拼音边界位图：`pinyin_arena` 往返保留每个拼写的 `pinyin_mask`、文本与 boundary bitmap；旧格式 `.ro` 被拒绝并在下次保存后重建。
   - 孤儿与旧版清理：加载或切换新代后，旧代 `index.v4.<old>.ro` 在引用释放后从磁盘删除，旧 `index.v3.snap` 被自动清理；共享缓存目录中的非 SnapFind 自有 `*.tmp` 文件/目录不被误删。
   - 页回收时机：保存/热切换后不调用 `trimMemory()`，仅在显式后台/托盘闲置调用时触发 `madvise(MADV_DONTNEED)`。
2. **热切换与并发安全（Rust 单测）**
   - `Owned → Mapped` 热切换后，`IndexStore::approx_heap_bytes()` 显著下降（只读段堆占用归零），且切换前后并发 `MetaCell::store()` 写入的 `size`/`mtime` 100% 保留。
   - 在途读者持有旧 `Arc<IndexStore>` 期间完成新代切换并触发旧代替换，旧读者仍可完整读完不出错，Drop 后旧文件才被物理删除。
3. **跨平台全量验收（`verify-all.sh --native`）**
   - Rust 全量单测 + `cargo check --lib` + `arm64`/`x86_64` OHOS `.so` 交叉编译 + ArkTS `domain-guard` + `hvigorw assembleHap`。

---

## Out of Scope

- **在 `mmap` 中直接原地增删条目（B-Tree / 可变磁盘索引）**：实时增删改继续由现有轻量内存 `Overlay` 层承接，保持只读段结构极简与零锁竞争。
- **对 `mmap` 只读段启用磁盘压缩（zstd/lz4）**：压缩会破坏零拷贝随机访问并迫使全量解压回堆，与本方案目标相悖。
- **保留 Snapshot V3 旧格式长期双写兼容**：升级后一次性静默重建 V4 并删除旧 V3 文件，避免维护两套持久化代码。

---

## Further Notes

- **鸿蒙沙盒 `mmap` 兼容性**：`index.v4.*.ro` 存放于应用私有 `cacheDir` / `filesDir`（本地 ext4/f2fs 沙盒存储，而非远程 hmdfs 共享目录），标准 `PROT_READ | MAP_PRIVATE` 只读映射完全受支持且不受 `FILE_ACCESS_PERSIST` 权限影响。
- **依赖选型**：优先使用 Rust 标准生态零开销只读封装（直接封装 `libc::mmap` / `munmap` / `madvise` 于 Unix/OHOS，或轻量 `memmap2` crate，Windows 宿主机测试环境同步支持），保持 `.so` 体积精简、零额外外部 C 依赖。
