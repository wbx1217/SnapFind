# SPEC-SCAN-V3: 百万级文件极速增量扫描与零浪费校验引擎

> **⚠️ 历史规格（SUPERSEDED，仅存档；2026-12-17 复核）**
>
> 本文描述的是 **Scan / Snapshot V3**：快照魔数 `"FSSR"`、头部与载荷各自 CRC32、V3 目录分组格式、`dir_mtime/dir_ctime` 双剪枝等。**该持久化/快照设计已被 V4 取代，不是当前实现，请勿据此验收或继续实现。**
>
> **当前持久化与冷启动契约**见 [`docs/SPEC-MMAP-INDEX-V4.md`](SPEC-MMAP-INDEX-V4.md)：V4 双文件只读 `mmap`（`index.v4.<id>.ro` + `index.v4.meta` + `index.v4.manifest`），**不设 CRC**，打开时做 O(N) 结构与 UTF-8 校验；旧 V3 快照/旧 `.ro` 不兼容并自动重建；首次扫描先以内存态可搜、后台落盘后原子热切换为只读映射，退后台/托盘闲置由 `trimMemory()` 回收干净页。
>
> **仍然有效的当前口径**：`MetaCell` 16B 紧凑布局与单字原子状态位（见本文件 §2 与当前源码；V4 `.meta` 侧车承载其元数据）、两阶段扫描、增量/全量分层、`statx` 回退、并发唯一名搜索、目录范围胶囊与 `Ctrl+K` 等扫描/交互原则；与当前实现的差异以 `SPEC-MMAP-INDEX-V4.md`、`SPEC-SEARCH-V2.md`、`SPEC-TREEMAP-VIEW.md`、`FEATURE-GAP.md` 为准。下文的 V3 快照格式、CRC、`FSSR` 魔数、v2→v3 升级步骤均为历史记录。

## Problem Statement

在鸿蒙 PC（2in1）真机上，当用户索引规模达到 **120 万级文件** 时，当前扫描与快照架构存在三个核心痛点：

1. **首次冷启动校验过慢（60 秒以上）**：阶段 1 遍历目录树、阶段 2a 对全部目录做全路径 `stat` 排序、阶段 2b 再次打开全部目录并对约 12 万个目录条目执行无用的 `fstatat`，重复开关目录 3 遍且浪费大量 syscall。
2. **二次打开依然重跑全量校验（同样 60 秒以上）**：现有快照（v2）不记录目录元数据，恢复后将全部 120 万条标记为未确认，导致每次冷启动无论磁盘有无变化，都会重新遍历 120 万条目录项、重新执行 120 万次 `fstatat`，并在结束后全量排序重写 ~40 MB 快照文件，耗时与功耗极高。
3. **快照读写自身开销大**：v2 快照落盘前需要为全部 120 万条拼装完整路径并执行 `O(N log N)` 排序，落盘与加载耗时随规模线性放大。

## Solution

吸收 Linux 非 root 沙箱环境下最快的开源文件索引实践（`plocate` 目录时间戳剪枝、`git` `racy-git` 防竞争窗口、`fd`/`dua-cli` 单次 `dir_fd` 复用、`statx` 按需字段查询），结合闪搜既有的紧凑内存存储（`IndexStore`）与视口实时水合（`hydratePaths`），将扫描与持久化架构升级为 **Scan Engine V3**：

- **Snapshot V3 零重建目录分组格式**：按目录分组顺序落盘并持久化每个目录的 `(dir_mtime, dir_ctime)`、子目录拓扑、文件已校验位以及**已去重的 `UniqueName` 与拼音表**；彻底消除落盘前的百万级路径拼装与全量排序，且冷启动加载免重算拼音与哈希去重（120 万文件冷启动恢复从 2~3 秒降至 **< 200 ms**）。
- **二次启动双剪枝增量扫描（60 秒 → 1~3 秒）**：冷启动默认执行增量模式。对每个目录仅比对一次 `(dir_mtime, dir_ctime)`，命中免检条件（时间戳未变、早于 `saved_at - 2s` 防竞争窗口、非热目录且旧快照文件均已校验）的目录**同时跳过 `readdir` 与文件 `fstatat`**，零 syscall 复用旧索引文件条目与元数据，仅沿已知子目录继续下探；无任何变动时跳过快照重写（0 字节写盘）。
- **首次冷启动去冗余 + 「搜得到」与「全盘算大小」解耦（体感 60 秒 → 4 秒）**：阶段 2 彻底跳过文件夹条目的 `fstatat`；移除阶段 2a 的全量目录预 `stat`，改按用户高频目录路径优先排序并在阶段 2b 复用已打开的 `dir_fd` 执行零路径解析的 `fstat(dir_fd)`；在内核允许时自动启用 `statx(AT_SYMLINK_NOFOLLOW | AT_STATX_DONT_SYNC, STATX_SIZE | STATX_MTIME)`，受限时无缝回退 `fstatat`。阶段 1 与热目录校准完成后即进入可搜就绪态，冷目录元数据在低优后台静默补齐。
- **百万级并发搜索提速**：当唯一名池规模超过阈值时，阶段 1 唯一名匹配自动按分块并行评估（保持块边界取消检查与确定性排序），显著压低 120 万文件单次按键延迟。
- **三态元数据与视口实时兜底**：在保持 `MetaCell` 16 字节紧凑布局不变的前提下，区分「本代实测校验（live-verified）」与「快照可信继承（inherited-verified）」。继承条目对排序、语法筛选（`size:`/`dm:`）与空间分布立即可用且不阻塞就绪态，同时在滚入搜索视口时仍由 `hydratePaths` 实时补测升级为 live-verified，确保屏幕所见 100% 为最新磁盘状态。
- **自动增量与手动全量分层 + Raycast 级键盘动作闭环**：应用自动启动默认走 1~3 秒极速增量；用户主动点击顶栏「重新扫描」执行强制全量校准；左侧点选索引目录在搜索框同步显示可一键清除的目录范围胶囊，选中任意结果按 `Ctrl+K` 可呼出键盘快捷动作面板。

## User Stories

1. As a HarmonyOS PC user with 1.2M indexed files, I want subsequent app launches to finish scanning and calibration in 1–3 seconds when few files changed, so that the app feels instantaneous and stops burning battery/CPU on every launch.
2. As a user who adds, deletes, or renames a file inside an old directory (even years old), I want the next incremental launch to detect the change immediately, so that my index never misses structural filesystem edits.
3. As a user who edits files in-place inside Desktop, Documents, Download, or directories modified within the last 7 days, I want incremental launch to re-stat those hot directories automatically, so that daily work reflects up-to-date sizes and timestamps immediately.
4. As a user who views search results from an old unchanged directory, I want visible rows to refresh their live size and modification time automatically on scroll, so that even rare in-place edits in cold directories appear accurate on screen.
5. As a user with 1.2M files opening the app for the very first time, I want initial metadata calibration to skip redundant directory `stat` calls and finish significantly faster, so that first-time setup is smooth and unobtrusive.
6. As a user whose files have not changed since the last session, I want the engine to skip rewriting the ~40 MB snapshot file on disk, so that SSD wear and background I/O stay near zero.
7. As a user who suspects an external tool overwrote an old file in-place without updating directory timestamps, I want clicking the top-bar Rescan button to force a full metadata calibration, so that I always have a one-click 100% ground-truth refresh.
8. As a user upgrading from an older version with a v2 snapshot on disk, I want the app to seamlessly discard the incompatible snapshot format and rebuild a v3 snapshot without errors or crashes, so that upgrades are completely transparent.
9. As a user who switches scan roots or exclusion rules in Scope Settings, I want the incremental scanner to respect the new configuration and never leak entries from excluded or deselected directories, so that scope boundaries remain strict.
10. As a user searching while a cold or incremental scan is in progress, I want search latency and UI responsiveness to remain unaffected because background scan workers run at lowered thread priority and publish snapshots atomically.
11. As a user opening the Treemap space view immediately after a fast incremental launch, I want directory sizes and file counts to be immediately available from inherited verified metadata without waiting for a 1-minute full rescan.
12. As a user running `size:` or `dm:` queries immediately after a fast incremental launch, I want inherited verified metadata to match accurately without falsely showing a long "calibrating" banner.
13. As a user who closes or backgrounds the app mid-calibration on first launch, I want partially verified entries saved in Snapshot v3 to be preserved on next launch, so that calibration resumes only for unverified directories instead of starting from zero.
14. As a user whose directory contains files modified within the same second as snapshot save, I want the scanner to re-verify that directory on next launch rather than trusting its timestamp, so that same-second race conditions never produce stale metadata.
15. As a user whose HarmonyOS sandbox blocks `statx` via seccomp, I want the scanner to fall back transparently to `fstatat` on the first failure without logging errors per file or losing functionality.
16. As a user with 1.2M files typing quickly in the search bar, I want unique-name matching to parallelize cleanly across CPU cores above a large-index threshold so keystroke-to-result latency stays snappy without stalling UI.
17. As a user who clicks an indexed directory in the left sidebar, I want to see a removable directory scope pill inside the search frame so the active directory filter is always visible and clearable with one click or Backspace.
18. As a keyboard-first user, I want pressing `Ctrl+K` while a result is selected to open a quick action menu (Open, Quick Preview, Reveal in Folder, Copy Path, Copy Name) so I never need to reach for the mouse.

## Implementation Decisions

### 1. Snapshot V3 目录分组格式与版本演进
> **历史小节（已被 V4 取代）**：以下 `"FSSR"` / V3 目录分组 / 头与载荷 CRC32 / 版本号 3 的设计仅作历史记录；当前实现为 `docs/SPEC-MMAP-INDEX-V4.md` 的 V4 双文件只读 `mmap` 格式（无 CRC，旧格式自动重建）。
- 升级快照格式版本号至 `3`（沿用魔数 `"FSSR"`，头部与载荷各自独立 CRC32 校验，尾部保留 `config_hash` 与新增的 `saved_at_sec`）。旧版本快照加载时直接返回无快照并触发一次完整冷扫描，随后自动落盘为 v3。
- 载荷改为**按目录分组顺序存储**：先写目录表（路径相对上一条目录做前缀压缩、目录 `dir_mtime`、目录 `dir_ctime`、直属文件数、子目录数及标记位），再按目录顺序连续写出直属文件条目（类型 `u8`、状态标记 `u8` 含 `ever_verified` 位、`size`、`mtime`、纯文件名）。
- 落盘直接按内存索引已有目录表顺序遍历，**完全消除百万级完整路径拼接与 `O(N log N)` 排序**；加载直接按目录写入构建器，消除百万次路径切分与目录哈希表查找。

### 2. 四态 `MetaCell`（16 字节零膨胀）
- 保持 `MetaCell` 16 字节（`size: AtomicU64` + `mtime: AtomicU32` + 单字原子 `word: AtomicU32`，编译期 `size_of::<MetaCell>() == 16` 断言）与 seqlock 无锁读布局不变；`word` 位布局为 `[FAILED:1][INHERITED:1][GEN:22][SEQ:8]`，`INHERITED_BIT` 与 `FAILED_BIT` 严格互斥，形成四态：
  - `unverified`（`gen == 0`）：从未确认；
  - `inherited`（`gen == current_gen | INHERITED_BIT`）：由快照经 `dir_mtime` 校验可信继承，对排序、`size:`/`dm:` 筛选与空间分布视为有效元数据，但视口水合仍会对其执行一次实时 `stat` 并升级为 `live-verified`；
  - `live-verified`（`gen == current_gen`）：本代经真实 `statx`/`fstatat` 或视口水合确认，视口水合直接跳过；
  - `failed`（`gen == current_gen | FAILED_BIT`）：本代 `stat` 失败，保留旧值不覆盖为 0。

### 3. `IndexStore` 目录元信息扩展
- `IndexStore` 新增与目录表等长的目录时间戳数组（每目录存储 `(dir_mtime, dir_ctime)` 及 `all_files_verified` 状态），内存开销在 8 万目录规模下仅约 1.3 MB。
- `IndexStore` 记录每个目录的已知直属子目录索引列表（用于增量剪枝跳过 `readdir` 时仍能准确下探所有子目录，绝不遗漏深层目录变更）。

### 4. 双模式扫描管线（`ScanMode::Incremental` vs `ScanMode::Full`）
- 扫描引擎接口新增 `ScanMode` 枚举：
  - `Incremental`（冷启动默认）：启用目录 `(dir_mtime, dir_ctime)` 双剪枝。
  - `Full`（用户手动点击「重新扫描」或配置变更导致无可用基线时）：全量 `readdir` + 全量文件 `statx`/`fstatat`。
- **增量剪枝判定规则**（同时满足全部条件才跳过该目录的 `readdir` 与文件 `fstatat`）：
  1. 当前处于 `ScanMode::Incremental` 且旧索引存在该目录且配置规则匹配（排除名单未变）；
  2. 当前目录的 `(cur_mtime, cur_ctime)` 严格等于旧快照中保存的 `(prev_mtime, prev_ctime)`；
  3. 满足 `racy-git` 安全边界：`cur_mtime < saved_at_sec - 2` 且 `cur_ctime < saved_at_sec - 2`；
  4. 不属于热目录：非用户顶层高频目录（`Desktop` / `Documents` / `Download`），且 `now_sec - cur_mtime > 7 天`；
  5. 旧快照中该目录全部文件均带有 `ever_verified` 标记（保证上次中途退出未校准完的目录会自动续跑）。
- 命中剪枝的目录：直接从旧索引零 syscall 复制直属文件条目并标记为 `inherited`，同时将其已知子目录推入并行工作队列继续检查。
- 未命中剪枝的目录：单次 `open(dir_fd)` 读取目录项并顺手 `fstat(dir_fd)` 记录最新 `(dir_mtime, dir_ctime)`，标记该目录进入阶段 2 元数据校准队列。

### 5. 首次冷启动去冗余与 `statx` 自适应探测
- 阶段 2 元数据校准**彻底跳过文件夹条目（`KIND_FOLDER`）的 `fstatat`**，直接置为已处理并推进进度计数。
- 移除阶段 2a 对全部目录执行全路径 `read_meta` 预排序的步骤，改为零 syscall 的路径优先级排序（桌面/文档/下载最优先，浅层目录优先于深层目录），在阶段 2b 已打开 `dir_fd` 时通过 `fstat(dir_fd)` 免费采集 `(dir_mtime, dir_ctime)` 写回目录表。
- 在 Unix/OHOS 平台封装 `stat_at_fast(dir_fd, name)`：首次尝试 `statx(dir_fd, name, AT_SYMLINK_NOFOLLOW | AT_STATX_DONT_SYNC, STATX_SIZE | STATX_MTIME)`，若内核或沙箱返回 `ENOSYS`/`EPERM`/`EACCES`，以全局原子标志永久回退到 `fstatat(dir_fd, name, AT_SYMLINK_NOFOLLOW)`，避免每次重试开销。

### 6. 百万级唯一名并发搜索与零变动免落盘
- 当唯一名池数量超过并行阈值（如 `>= 64_000`）且未命中稀疏 `within` 收窄时，阶段 1 唯一名评估按块分配给有界工作线程（2~4 线程）并行计算 `NameMatchMeta`，每个块边界检查取消标志，保证百万级索引下的按键响应速度。
- 扫描完成时仅当 `added > 0 || removed > 0 || updated > 0 || newly_stat_verified > 0` 才推进 `persist_version` 并触发快照落盘；增量扫描零变动时完全跳过写盘。
- N-API 侧保持向后兼容：`updateScanRoots` / `initEngine` 默认走 `Incremental` 模式，新增可选布尔参数 `forceFull`（手动点击「重新扫描」时传 `true`，其余启动与配置检查路径传 `false`）。

### 7. 搜索框目录范围胶囊与 `Ctrl+K` 快捷动作面板
- 左侧边栏点选索引目录后，搜索框内联展示可移除的 `目录: <目录名> ×` 胶囊，支持点击叉号或空输入按 `Backspace` 一键清除。
- 主列表选中任意文件时，支持快捷键 `Ctrl+K` 呼出快捷动作菜单（打开、快速预览、在文件管理器中定位、复制完整路径、复制文件名）。

## Testing Decisions

好测试只验证外部可观测行为与核心不变量，不耦合内部私有辅助函数：

- **最高测试接缝**：
  1. **快照持久化接缝**（`snapshot` 模块）：验证 v3 序列化/反序列化完整保留目录 `(dir_mtime, dir_ctime)`、文件 `ever_verified` 标记与子目录结构；验证损坏 CRC、截断文件、旧版本 v2 文件被安全拒绝；验证 20 万条目规模下保存与加载时间与无排序回归。
  2. **引擎级增量扫描接缝**（`engine` / `scanner` 模块，在临时真实目录树上运行）：
     - 冷目录未变时，增量扫描复用旧元数据、零新增 `fstatat`、不触发无用快照重写；
     - 冷目录中新增、删除、重命名单个文件时，增量扫描 100% 检出并更新该目录；
     - 深层子目录变动（父目录 `mtime` 未变、孙目录 `mtime` 变）时，增量扫描仍 100% 沿着已知子目录链路检出孙目录变更；
     - `racy-git` 边界（`dir_mtime >= saved_at_sec - 2`）不会被错误跳过；
     - 中途未校验完的目录（`ever_verified == false`）下次启动自动续跑校验；
     - 热目录（近 7 天内）与 `ScanMode::Full` 强制重扫能够捕获原地覆写的文件大小/时间变化；
     - 视口水合接缝（`hydrate` 模块）：`inherited` 条目首次滚入视口时执行真实 `stat` 并升级为 `live-verified`，二次水合跳过 syscall。
  3. **既有全量护栏**：沿用仓库四合一验证脚本（Rust 单测 + `cargo check --lib` + `domain-guard` + `hvigorw assembleHap` + 双架构 `.so` 交叉编译）。

## Out of Scope

- 不引入需要 root / `CAP_SYS_ADMIN` 权限的 `fanotify` 或受沙箱 seccomp 限制的 `io_uring`。
- 不对全盘数万个目录挂载常驻递归 `fileIo.createWatcher`（保留现有的顶层 ≤ 8 个高频根目录浅层监听 + 获焦刷新机制）。
- 不做跨设备分布式文件同步或文件内容全文检索。

## Further Notes

- **洁净室合规**：所有数据结构、目录剪枝算法与快照编码均为闪搜自有洁净室实现，仅借鉴 POSIX 文件系统通用原理与开源社区公开设计思想。
- **里程碑拆分建议**：
  - **M1**：Snapshot V3 目录分组格式 + `MetaCell` 三态（`inherited` / `live-verified`）+ `IndexStore` 目录时间戳与子目录索引。
  - **M2**：首次冷启动去冗余（跳过文件夹 `fstatat`、移除阶段 2a 预扫、`statx` 自动回退）+ `ScanMode::Incremental` 双剪枝扫描管线 + 零变动免写盘。
  - **M3**：N-API `forceFull` 透传、前端手动「重新扫描」接全量模式、全量回归测试与真机 120 万文件性能对比验收。
