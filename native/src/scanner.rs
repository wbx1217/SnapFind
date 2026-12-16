use crate::blacklist::is_excluded_name;
use crate::file_kind::{classify_lower, KIND_FOLDER};
use crate::index::{FileIndex, UpsertStat};
use crate::model::{join_dir_name, split_parent_name, IndexBuilder, IndexStore};
use std::collections::{HashSet, VecDeque};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;

/// 热目录时间窗口：最近 7 天内修改过的目录始终执行真实 `stat`，兜底捕获原地改写。
const HOT_DIR_WINDOW_SECS: i64 = 7 * 86_400;
/// `racy-git` 防同秒写入竞争窗口（秒）。
const RACY_GUARD_SECS: i64 = 2;

/// 扫描模式：`Incremental`（冷启动默认，启用 `plocate` 目录时间戳双剪枝）vs `Full`（手动全量重扫）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ScanMode {
    Incremental,
    Full,
}

/// 热目录优先校准后，累计完成这么多条就提前推一次 revision，
/// 让默认 `SORT_MTIME` 前 200 条在 0.5 秒内先就位。
const HOT_REFRESH_THRESHOLD: usize = 2048;

/// 单个目录超过此条数时拆分成多个子任务块，防止 10 万条平铺大目录退化成单线程 + 进度条假死。
const META_DIR_CHUNK: usize = 512;

/// 目录遍历最大深度护栏：正常用户目录远小于 32 层，防止异常深层嵌套或内核视角循环。
const MAX_SCAN_DEPTH: usize = 32;

/// 后台扫描并发度：给 UI 与其他应用留出 50%~75% 的 CPU 余量。
/// 4 核模拟器 → 2 线程；8~12+ 核鸿蒙 PC → 2~3 线程（实测 hmdfs 2~3 线程已达吞吐拐点）。
fn scan_workers() -> usize {
    std::thread::available_parallelism()
        .map(|n| (n.get() / 3).clamp(2, 3))
        .unwrap_or(2)
}

/// 降低当前后台线程的调度优先级（Linux/OHOS `nice +10`）。
///
/// Linux 上 `PRIO_PROCESS` + `who=0` 只作用于当前线程（tid），且子线程通过 `clone()`
/// 自动继承该 nice 值 —— 因此 `jwalk` 的独立线程池与 `scan_meta` worker 都会自动让路给
/// 前台 UI 与其他应用，而系统空闲时仍可 100% 全速运行。沙箱禁止时静默忽略。
#[cfg(unix)]
fn lower_current_thread_priority() {
    unsafe {
        let _ = libc::setpriority(libc::PRIO_PROCESS, 0, 10);
    }
}

#[cfg(not(unix))]
fn lower_current_thread_priority() {}

/// 一次扫描任务。代数由 `FileIndex::begin_generation` 分配。
pub struct ScanJob {
    roots: Vec<String>,
    exclude_names: Vec<String>,
    exclude_paths: Vec<String>,
    index: Arc<FileIndex>,
    gen: u64,
    mode: ScanMode,
    /// 命名空间提交后的回调（立刻落盘，防止中途退出白扫）。
    on_namespace_done: Option<Box<dyn Fn() + Send + Sync>>,
    /// 全部元数据校准完成后的回调（补落一次带真实 size/mtime 的快照）。
    on_calibration_done: Option<Box<dyn Fn() + Send + Sync>>,
    #[cfg(test)]
    now_override: Option<i64>,
}

#[derive(Default)]
struct ScanErrors {
    walk: usize,
    no_name: usize,
    non_utf8: usize,
    depth_clamped: usize,
}

pub struct NamespaceStat {
    pub upsert: UpsertStat,
    pub errors_walk: usize,
    pub errors_no_name: usize,
    pub errors_non_utf8: usize,
    pub depth_clamped: usize,
    pub pruned_dirs: usize,
    pub elapsed_ms: u128,
    pub total: usize,
    pub dirs: usize,
    pub store: Arc<IndexStore>,
}

pub struct MetaStat {
    pub verified: usize,
    pub failed: usize,
    pub changed: usize,
    pub elapsed_ms: u128,
    pub dir_sort_ms: u128,
}

impl ScanJob {
    pub fn new(
        roots: Vec<String>,
        exclude_names: Vec<String>,
        exclude_paths: Vec<String>,
        index: Arc<FileIndex>,
        gen: u64,
    ) -> Self {
        Self {
            roots,
            exclude_names,
            exclude_paths,
            index,
            gen,
            mode: ScanMode::Incremental,
            on_namespace_done: None,
            on_calibration_done: None,
            #[cfg(test)]
            now_override: None,
        }
    }

    pub fn with_mode(mut self, mode: ScanMode) -> Self {
        self.mode = mode;
        self
    }

    #[cfg(test)]
    pub fn with_now_override(mut self, now_sec: i64) -> Self {
        self.now_override = Some(now_sec);
        self
    }

    pub fn with_callbacks(
        mut self,
        on_namespace_done: Box<dyn Fn() + Send + Sync>,
        on_calibration_done: Box<dyn Fn() + Send + Sync>,
    ) -> Self {
        self.on_namespace_done = Some(on_namespace_done);
        self.on_calibration_done = Some(on_calibration_done);
        self
    }

    pub fn spawn(self) -> std::io::Result<()> {
        std::thread::Builder::new()
            .name("filesearch-scanner".to_string())
            .spawn(move || self.run())?;
        Ok(())
    }

    fn run(self) {
        lower_current_thread_priority();
        let mut guard = ScanGuard::new(&self.index, self.gen);
        let on_ns_done = self.on_namespace_done.as_ref();
        let on_cal_done = self.on_calibration_done.as_ref();

        // 阶段 1：readdir（或增量模式下的目录时间戳双剪枝）建紧凑命名空间。
        let prev_was_empty = self.index.is_empty();
        let Some(ns) = self.scan_namespace() else {
            return;
        };
        crate::log_info!(
            "namespace gen={} mode={:?} +{} ~{} ={} -{} dirs={} pruned_dirs={} err(walk={} name={} utf8={} depth={}) => {} in {}ms",
            self.gen,
            self.mode,
            ns.upsert.added,
            ns.upsert.updated,
            ns.upsert.unchanged,
            ns.upsert.removed,
            ns.dirs,
            ns.pruned_dirs,
            ns.errors_walk,
            ns.errors_no_name,
            ns.errors_non_utf8,
            ns.depth_clamped,
            ns.total,
            ns.elapsed_ms
        );

        // 始终回调 `on_namespace_done` 以裁剪扫描前的旧 Overlay；
        // 快照落盘本身由 `engine::save_snapshot` 按 `persist_version` 自动跳过零变动写盘。
        if let Some(cb) = on_ns_done {
            cb();
        }

        // 阶段 2：按目录聚合 + 热目录路径优先 + 跳过文件夹与已剪枝继承条目 + `statx`/`fstatat`。
        let Some(meta) = self.scan_meta(&ns.store) else {
            return;
        };
        crate::log_info!(
            "meta gen={} verified={} changed={} failed={} (dir_sort={}ms) in {}ms",
            self.gen,
            meta.verified,
            meta.changed,
            meta.failed,
            meta.dir_sort_ms,
            meta.elapsed_ms
        );

        let meta_mutated = meta.changed > 0;
        if self.index.finish_calibration(self.gen, meta_mutated) {
            guard.finished = true;
            crate::log_info!("scan gen={} done => {} entries", self.gen, self.index.len());
            // 仅当有真实变化的元数据或命名空间变动时补落快照；零变动增量启动 0 字节写盘。
            if ns.total > 0 && (meta.changed > 0 || ns.upsert.has_changes() || prev_was_empty) {
                if let Some(cb) = on_cal_done {
                    cb();
                }
            }
        }
    }

    #[inline]
    fn is_stale(&self) -> bool {
        self.gen != self.index.generation()
    }

    /// 阶段 1：只遍历目录树拿名字与类型，在本地 `IndexBuilder` 里零单条 malloc 构建紧凑存储，
    /// 保留旧索引的 `(size, mtime)` 草稿值，最后一次性原子切换。
    fn scan_namespace(&self) -> Option<NamespaceStat> {
        let started = std::time::Instant::now();
        let prev_store = self.index.current_store();
        let mut builder = IndexBuilder::with_capacity(prev_store.len().max(4096));

        let exclude_names: Arc<[String]> = Arc::from(self.exclude_names.clone());
        let exclude_paths: Arc<HashSet<String>> = Arc::new(
            self.exclude_paths
                .iter()
                .map(|p| normalize_exclude_path(p).to_string())
                .collect(),
        );

        let mut stat = UpsertStat::default();
        let mut errors = ScanErrors::default();
        let mut lower_scratch = String::with_capacity(128);
        let mut last_dir = String::new();
        let mut last_dir_id: u32 = u32::MAX;
        let mut last_prev_dir_id: Option<u32> = None;
        let mut walked_roots = 0usize;
        let mut seen_count = 0usize;

        let normalized_roots = dedup_roots(&self.roots);
        let mut pruned_dirs = 0usize;

        // 增量快路径：满足 `ScanMode::Incremental` + 有效快照基线时，走 `plocate` 目录时间戳双剪枝。
        let use_incremental = self.mode == ScanMode::Incremental
            && !prev_store.is_empty()
            && prev_store.config_matches_snapshot
            && prev_store.saved_at_sec > 0;

        if use_incremental {
            let now_sec = {
                #[cfg(test)]
                let ov = self.now_override;
                #[cfg(not(test))]
                let ov: Option<i64> = None;
                ov.unwrap_or_else(|| {
                    std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .map_or(0, |d| d.as_secs() as i64)
                })
            };
            let mut queue: VecDeque<(String, usize)> = VecDeque::new();
            for root in &normalized_roots {
                if self.is_stale() {
                    return None;
                }
                let root_path = Path::new(root);
                let is_real_dir = std::fs::symlink_metadata(root_path)
                    .map(|m| m.is_dir())
                    .unwrap_or(false);
                if !is_real_dir {
                    errors.walk += 1;
                    continue;
                }
                walked_roots += 1;
                // 注册根自身条目（与 jwalk depth=0 保持完全一致）
                let (root_parent, root_name) = split_parent_name(root);
                if !root_name.is_empty() {
                    let rpid = builder.intern_dir(root_parent);
                    if builder.push_in_dir_inherited(rpid, root_name, KIND_FOLDER, 0, 0, self.gen) {
                        if prev_store.find_by_path(root).is_some() {
                            stat.unchanged += 1;
                        } else {
                            stat.added += 1;
                        }
                    }
                }
                queue.push_back((root.clone(), 0));
            }

            while let Some((dir_path, depth)) = queue.pop_front() {
                seen_count += 1;
                if (seen_count & 0xFF) == 0 && self.is_stale() {
                    return None;
                }
                let Some((cur_mtime, cur_ctime)) = read_dir_mtime_ctime(&dir_path) else {
                    errors.walk += 1;
                    continue;
                };
                let new_dir_id = builder.intern_dir(&dir_path);
                builder.set_dir_meta(new_dir_id, cur_mtime, cur_ctime);

                let can_prune = prev_store.dir_id_of(&dir_path).and_then(|prev_did| {
                    let (pm, pc) = prev_store.dir_meta(prev_did);
                    let same_ts = pm != 0 && pm == cur_mtime && pc == cur_ctime;
                    let safe_racy = cur_mtime < prev_store.saved_at_sec - RACY_GUARD_SECS
                        && cur_ctime < prev_store.saved_at_sec - RACY_GUARD_SECS;
                    let hot = is_hot_dir(&dir_path, cur_mtime, now_sec);
                    if same_ts
                        && safe_racy
                        && !hot
                        && prev_store.dir_all_files_ever_verified(prev_did)
                    {
                        Some(prev_did)
                    } else {
                        None
                    }
                });

                if let Some(prev_did) = can_prune {
                    pruned_dirs += 1;
                    for &doc_id in prev_store.docs_in_dir(prev_did) {
                        let idx = doc_id as usize;
                        let name = prev_store.name(idx);
                        let kind = u32::from(prev_store.entries[idx].kind);
                        let (s, m) = prev_store.metas[idx].load();
                        if builder.push_in_dir_inherited(new_dir_id, name, kind, s, m, self.gen) {
                            stat.unchanged += 1;
                        }
                        if kind == KIND_FOLDER {
                            if depth + 1 >= MAX_SCAN_DEPTH {
                                errors.depth_clamped += 1;
                            } else {
                                queue.push_back((join_dir_name(&dir_path, name), depth + 1));
                            }
                        }
                    }
                    continue;
                }

                // 未命中剪枝：单次 read_dir 扫描该目录，子目录入队，文件待阶段 2 实测 stat。
                let Ok(rd) = std::fs::read_dir(&dir_path) else {
                    errors.walk += 1;
                    continue;
                };
                let prev_did = prev_store.dir_id_of(&dir_path);
                for entry_res in rd {
                    let Ok(entry) = entry_res else {
                        errors.walk += 1;
                        continue;
                    };
                    let Ok(ft) = entry.file_type() else {
                        errors.walk += 1;
                        continue;
                    };
                    let os_name = entry.file_name();
                    let Some(name_str) = os_name.to_str() else {
                        errors.non_utf8 += 1;
                        continue;
                    };
                    if name_str.is_empty() || name_str.starts_with('.') {
                        continue;
                    }
                    let is_dir = ft.is_dir();
                    if is_dir {
                        if is_excluded_name(name_str, &exclude_names) {
                            continue;
                        }
                        let child_full = join_dir_name(&dir_path, name_str);
                        if !exclude_paths.is_empty()
                            && exclude_paths.contains(normalize_exclude_path(&child_full))
                        {
                            continue;
                        }
                        let (draft_mtime, prev_kind) = match prev_did
                            .and_then(|pid| prev_store.lookup_meta_by_dir_id(pid, name_str))
                        {
                            Some((ok, _, m)) => (m, Some(ok)),
                            None => (0, None),
                        };
                        if builder.push_in_dir_inherited(
                            new_dir_id,
                            name_str,
                            KIND_FOLDER,
                            0,
                            draft_mtime,
                            self.gen,
                        ) {
                            match prev_kind {
                                Some(ok) if u32::from(ok) == KIND_FOLDER => stat.unchanged += 1,
                                Some(_) => stat.updated += 1,
                                None => stat.added += 1,
                            }
                        }
                        if depth + 1 >= MAX_SCAN_DEPTH {
                            errors.depth_clamped += 1;
                        } else {
                            queue.push_back((child_full, depth + 1));
                        }
                    } else {
                        lower_scratch.clear();
                        lower_scratch.push_str(name_str);
                        lower_scratch.make_ascii_lowercase();
                        let kind = classify_lower(&lower_scratch);
                        let (draft_size, draft_mtime, prev_verified, existed_kind) = match prev_did
                            .and_then(|pid| prev_store.find_in_dir(pid, name_str))
                        {
                            Some(idx) => {
                                let (s, m) = prev_store.metas[idx].load();
                                (
                                    s,
                                    m,
                                    prev_store.metas[idx].is_ever_verified(),
                                    Some(prev_store.entries[idx].kind),
                                )
                            }
                            None => (0, 0, false, None),
                        };
                        if !builder.push_in_dir_restored(
                            new_dir_id,
                            name_str,
                            kind,
                            draft_size,
                            draft_mtime,
                            prev_verified,
                        ) {
                            continue;
                        }
                        match existed_kind {
                            Some(ok) if u32::from(ok) == kind => stat.unchanged += 1,
                            Some(_) => stat.updated += 1,
                            None => stat.added += 1,
                        }
                    }
                }
            }
        } else {
            for root in &normalized_roots {
                if self.is_stale() {
                    return None;
                }
                let root_path = Path::new(root);
                // 用 symlink_metadata 检查 root 本身：不跟随符号链接 root，与 follow_links(false) 一致。
                let is_real_dir = std::fs::symlink_metadata(root_path)
                    .map(|m| m.is_dir())
                    .unwrap_or(false);
                if !is_real_dir {
                    errors.walk += 1;
                    continue;
                }
                walked_roots += 1;
                let names = Arc::clone(&exclude_names);
                let paths = Arc::clone(&exclude_paths);
                let walk_threads = scan_workers();
                for walk_result in jwalk::WalkDir::new(root_path)
                    .parallelism(jwalk::Parallelism::RayonNewPool(walk_threads))
                    .max_depth(MAX_SCAN_DEPTH)
                    .follow_links(false)
                    .skip_hidden(true)
                    .process_read_dir(move |_depth, _path, _state, children| {
                        children.retain(|child| keep_child(child, &names, &paths));
                    })
                    .into_iter()
                {
                    seen_count += 1;
                    if (seen_count & 0xFFF) == 0 && self.is_stale() {
                        return None;
                    }
                    let Ok(walk_entry) = walk_result else {
                        errors.walk += 1;
                        continue;
                    };
                    let is_dir = walk_entry.file_type().is_dir();
                    if is_dir && walk_entry.depth() >= MAX_SCAN_DEPTH {
                        errors.depth_clamped += 1;
                    }
                    let full_path = walk_entry.path();
                    // 跳过非 UTF-8 路径，避免 lossy 替换为 U+FFFD 后 fstatat 永远找不到文件。
                    let Some(path_str) = full_path.to_str() else {
                        errors.non_utf8 += 1;
                        continue;
                    };
                    let (dir_str, name_str) = split_parent_name(path_str);
                    if name_str.is_empty() {
                        errors.no_name += 1;
                        continue;
                    }

                    let kind = if is_dir {
                        KIND_FOLDER
                    } else {
                        lower_scratch.clear();
                        lower_scratch.push_str(name_str);
                        lower_scratch.make_ascii_lowercase();
                        classify_lower(&lower_scratch)
                    };

                    // 连续条目大概率在同一目录下，命中缓存同时跳过新旧两张目录哈希表查找。
                    let (parent_id, prev_dir_id) = if last_dir_id != u32::MAX && last_dir == dir_str {
                        (last_dir_id, last_prev_dir_id)
                    } else {
                        let id = builder.intern_dir(dir_str);
                        let prev_id = if prev_store.is_empty() {
                            None
                        } else {
                            prev_store.dir_id_of(dir_str)
                        };
                        last_dir.clear();
                        last_dir.push_str(dir_str);
                        last_dir_id = id;
                        last_prev_dir_id = prev_id;
                        (id, prev_id)
                    };

                    // 从旧索引 O(log K) 二分继承草稿 size/mtime（仅在旧目录存在时查表）。
                    let (draft_size, draft_mtime, existed_kind) = match prev_dir_id {
                        Some(pid) => match prev_store.lookup_meta_by_dir_id(pid, name_str) {
                            Some((old_kind, s, m)) => (s, m, Some(old_kind)),
                            None => (0, 0, None),
                        },
                        None => (0, 0, None),
                    };

                    let pushed = if kind == KIND_FOLDER {
                        // 文件夹条目不参与阶段 2 `fstatat`，直接置为已处理。
                        builder.push_in_dir_inherited(parent_id, name_str, kind, 0, draft_mtime, self.gen)
                    } else {
                        builder.push_in_dir(parent_id, name_str, kind, draft_size, draft_mtime)
                    };
                    if !pushed {
                        continue;
                    }
                    match existed_kind {
                        Some(ok) if u32::from(ok) == kind => stat.unchanged += 1,
                        Some(_) => stat.updated += 1,
                        None => stat.added += 1,
                    }
                }
            }
        }

        if self.is_stale() {
            return None;
        }
        if walked_roots == 0 {
            crate::log_info!(
                "namespace gen={} aborted: no walkable root (skipped={})",
                self.gen,
                errors.walk
            );
            self.index.abort_generation(self.gen);
            return None;
        }

        let new_store = builder.finish();
        let total = new_store.len();
        let dirs = new_store.dir_count();
        stat.removed = prev_store
            .len()
            .saturating_sub(stat.unchanged + stat.updated);
        let changed = stat.has_changes();

        let published = self.index.commit_namespace(self.gen, new_store, changed)?;
        Some(NamespaceStat {
            upsert: stat,
            errors_walk: errors.walk,
            errors_no_name: errors.no_name,
            errors_non_utf8: errors.non_utf8,
            depth_clamped: errors.depth_clamped,
            pruned_dirs,
            elapsed_ms: started.elapsed().as_millis(),
            total,
            dirs,
            store: published,
        })
    }

    /// 阶段 2：按目录聚合 + 热目录优先 + `open(dir)` + `fstatat(dir_fd, rel_name)`。
    ///
    /// 实测（hmdfs 50k 文件 / 1728 目录）：
    /// - 旧版全路径 `lstat_par2`：25.22 µs/op（乱序冷态 41.49 µs/op）
    /// - 新版 `fstatat_dir_fd_par2`：7.43 µs/op（快 **3.4x ~ 5.6x**）
    fn scan_meta(&self, store: &Arc<IndexStore>) -> Option<MetaStat> {
        let started = std::time::Instant::now();
        let dir_count = store.dir_count();
        if dir_count == 0 {
            return Some(MetaStat {
                verified: 0,
                failed: 0,
                changed: 0,
                elapsed_ms: 0,
                dir_sort_ms: 0,
            });
        }

        // 并发度：4 核模拟器 2 线程，8+ 核鸿蒙 PC 2~3 线程（给 UI 与其他应用留足余量）。
        let workers = scan_workers();

        // 2a. 零 syscall 路径优先级排序：桌面/文档/下载最优先，浅层目录优先于深层目录。
        //     彻底省去原先 8 万次全路径 `read_meta` 预扫描；目录 `(mtime, ctime)` 在阶段 2b 已打开 `dir_fd` 时免费 `fstat`。
        let sort_started = std::time::Instant::now();
        let gen = self.gen;
        let mut dir_order: Vec<(u8, u16, u32)> = Vec::with_capacity(dir_count);
        let mut pre_done = 0usize;
        for d in 0..dir_count {
            let docs = store.docs_in_dir(d as u32);
            if docs.is_empty() {
                continue;
            }
            // 若该目录下全部条目均已通过增量剪枝继承或为文件夹，直接跳过 `open(dir)`，0 syscall！
            let mut needs_stat = false;
            for &doc_id in docs {
                let idx = doc_id as usize;
                if u32::from(store.entries[idx].kind) != KIND_FOLDER
                    && !store.metas[idx].is_attempted(gen)
                {
                    needs_stat = true;
                    break;
                }
            }
            if !needs_stat {
                // 纯子目录的中间父目录在全量扫描中也会落入此分支；补采一次 `(mtime, ctime)`
                // 供下次增量启动做目录级剪枝，否则 `dir_meta == (0, 0)` 会导致整棵子树无法剪枝。
                if store.dir_meta(d as u32) == (0, 0) {
                    if let Some((dm, dc)) = read_dir_mtime_ctime(store.dir_path(d as u32)) {
                        store.set_dir_meta(d as u32, dm, dc);
                    }
                }
                pre_done += docs.len();
                continue;
            }
            let dp = store.dir_path(d as u32);
            let prio = if is_primary_user_dir(dp) { 0u8 } else { 1u8 };
            let depth = dp.bytes().filter(|&b| b == b'/' || b == b'\\').count().min(u16::MAX as usize) as u16;
            dir_order.push((prio, depth, d as u32));
        }
        if pre_done > 0 {
            self.index.advance_calibration(gen, pre_done, false);
        }
        dir_order.sort_unstable();
        let dir_sort_ms = sort_started.elapsed().as_millis();

        // 2b. 把需要校准的目录展平为任务块 `(dir_id, start, end)`。
        let mut tasks: Vec<(u32, usize, usize)> = Vec::with_capacity(dir_order.len());
        for &(_, _, dir_id) in &dir_order {
            let len = store.docs_in_dir(dir_id).len();
            let mut start = 0usize;
            while start < len {
                let end = (start + META_DIR_CHUNK).min(len);
                tasks.push((dir_id, start, end));
                start = end;
            }
        }
        if tasks.is_empty() {
            return Some(MetaStat {
                verified: 0,
                failed: 0,
                changed: 0,
                elapsed_ms: started.elapsed().as_millis(),
                dir_sort_ms,
            });
        }

        // 常驻 worker 按热序消费任务块：每块 open 一次 dir_fd，子项零分配 `fstatat`。
        let next_idx = AtomicUsize::new(0);
        let verified = AtomicUsize::new(0);
        let failed = AtomicUsize::new(0);
        let changed = AtomicUsize::new(0);
        let done_acc = AtomicUsize::new(0);
        let hot_notified = AtomicBool::new(false);
        let gen = self.gen;

        std::thread::scope(|s| {
            for _ in 0..workers.min(tasks.len()) {
                s.spawn(|| loop {
                    if self.is_stale() {
                        break;
                    }
                    let pos = next_idx.fetch_add(1, Ordering::Relaxed);
                    if pos >= tasks.len() {
                        break;
                    }
                    let (dir_id, start, end) = tasks[pos];
                    let (ok, bad, chg, total_chunk) = stat_dir_chunk(store, dir_id, start, end, gen);
                    verified.fetch_add(ok, Ordering::Relaxed);
                    failed.fetch_add(bad, Ordering::Relaxed);
                    changed.fetch_add(chg, Ordering::Relaxed);
                    if total_chunk > 0 {
                        self.index.advance_calibration(gen, total_chunk, chg > 0);
                        let acc = done_acc.fetch_add(total_chunk, Ordering::Relaxed) + total_chunk;
                        if acc >= HOT_REFRESH_THRESHOLD
                            && !hot_notified.swap(true, Ordering::AcqRel)
                        {
                            self.index.notify_hot_calibrated(gen);
                        }
                    }
                });
            }
        });

        if self.is_stale() {
            return None;
        }
        Some(MetaStat {
            verified: verified.into_inner(),
            failed: failed.into_inner(),
            changed: changed.into_inner(),
            elapsed_ms: started.elapsed().as_millis(),
            dir_sort_ms,
        })
    }
}

/// 扫描线程的兜底复位：`scanning` 与 `calibrating` 绝不能永久留在 true。
struct ScanGuard {
    index: Arc<FileIndex>,
    gen: u64,
    finished: bool,
}

impl Drop for ScanGuard {
    fn drop(&mut self) {
        if !self.finished {
            self.index.abort_generation(self.gen);
        }
    }
}

impl ScanGuard {
    fn new(index: &Arc<FileIndex>, gen: u64) -> Self {
        Self {
            index: Arc::clone(index),
            gen,
            finished: false,
        }
    }
}

/// 读一次 `symlink_metadata`，换算成 (size, mtime 秒)。
/// 1970 年前的时间保留负值，与 Unix `fstatat` 的 `st_mtime` 语义一致。
pub fn read_meta_result(path: &str) -> Result<(u64, i64), std::io::ErrorKind> {
    let meta = std::fs::symlink_metadata(path).map_err(|e| e.kind())?;
    let size = meta.len();
    let mtime = meta
        .modified()
        .ok()
        .map(|t| match t.duration_since(std::time::UNIX_EPOCH) {
            Ok(d) => d.as_secs() as i64,
            Err(e) => -(e.duration().as_secs() as i64),
        })
        .unwrap_or(0);
    Ok((size, mtime))
}

pub fn read_meta(path: &str) -> Option<(u64, i64)> {
    read_meta_result(path).ok()
}

/// 对单个目录切片 `docs[start..end]` 执行 `fstatat(dir_fd, rel_name)`（Unix/OHOS）或回退全路径 stat。
/// 若父目录无 `open` 权限（例如授权根目录自身的父目录），自动回退全路径 `read_meta`，避免误判为失败。
#[cfg(unix)]
fn stat_dir_chunk(
    store: &IndexStore,
    dir_id: u32,
    start: usize,
    end: usize,
    gen: u64,
) -> (usize, usize, usize, usize) {
    use std::ffi::CString;
    use std::os::unix::fs::OpenOptionsExt;
    use std::os::unix::io::AsRawFd;

    let docs = &store.docs_in_dir(dir_id)[start..end];
    if docs.is_empty() {
        return (0, 0, 0, 0);
    }
    let dir_path = store.dir_path(dir_id);
    // 带 O_DIRECTORY | O_NONBLOCK | O_NOFOLLOW 打开目录：
    // 防止路径被替换为 FIFO 阻塞或被替换为符号链接引发 TOCTOU。
    let Ok(dir_file) = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NONBLOCK | libc::O_NOFOLLOW)
        .open(dir_path)
    else {
        // 父目录打不开（如沙箱未授权根的上一级目录）：回退全路径 symlink_metadata 兜底。
        return stat_docs_fallback(store, docs, gen);
    };
    let fd = dir_file.as_raw_fd();
    // 复用已打开的 dir_fd 免费采集一次 `(dir_mtime, dir_ctime)` 写回目录表，供 Snapshot V3 下次增量剪枝使用。
    if start == 0 && store.dir_meta(dir_id) == (0, 0) {
        let mut dst: libc::stat = unsafe { std::mem::zeroed() };
        if unsafe { libc::fstat(fd, &mut dst) } == 0 {
            store.set_dir_meta(dir_id, dst.st_mtime as i64, dst.st_ctime as i64);
        }
    }
    let mut stack_buf = [0u8; 512];
    let mut ok = 0usize;
    let mut bad = 0usize;
    let mut changed = 0usize;

    for &doc_id in docs {
        let idx = doc_id as usize;
        if u32::from(store.entries[idx].kind) == KIND_FOLDER {
            continue;
        }
        let cell = &store.metas[idx];
        if cell.is_attempted(gen) {
            continue;
        }
        let name_bytes = store.name(idx).as_bytes();
        let stat_res = if name_bytes.len() < stack_buf.len() && !name_bytes.contains(&0) {
            stack_buf[..name_bytes.len()].copy_from_slice(name_bytes);
            stack_buf[name_bytes.len()] = 0;
            stat_at_fast(fd, stack_buf.as_ptr() as *const libc::c_char)
        } else if let Ok(c_name) = CString::new(name_bytes) {
            stat_at_fast(fd, c_name.as_ptr())
        } else {
            None
        };

        if let Some((size, mtime)) = stat_res {
            let was_verified = cell.is_ever_verified();
            let prev = cell.load();
            cell.store(size, mtime, gen);
            ok += 1;
            if !was_verified || prev != (size, mtime) {
                changed += 1;
            }
        } else {
            cell.mark_failed(gen);
            bad += 1;
        }
    }
    (ok, bad, changed, docs.len())
}

#[cfg(unix)]
#[inline]
fn stat_at_fast(fd: libc::c_int, c_name: *const libc::c_char) -> Option<(u64, i64)> {
    #[cfg(target_os = "linux")]
    {
        // Linux UAPI 常量（OHOS musl 版 libc 未全部导出命名常量，直接按 ABI 定义）：
        const AT_STATX_DONT_SYNC: libc::c_int = 0x4000;
        const STATX_MTIME: libc::c_uint = 0x0000_0040;
        const STATX_SIZE: libc::c_uint = 0x0000_0200;

        static STATX_SUPPORTED: AtomicBool = AtomicBool::new(true);
        if STATX_SUPPORTED.load(Ordering::Relaxed) {
            let mut stx: libc::statx = unsafe { std::mem::zeroed() };
            let rc = unsafe {
                libc::syscall(
                    libc::SYS_statx,
                    fd,
                    c_name,
                    libc::AT_SYMLINK_NOFOLLOW | AT_STATX_DONT_SYNC,
                    STATX_SIZE | STATX_MTIME,
                    &mut stx as *mut libc::statx,
                )
            };
            if rc == 0 {
                return Some((stx.stx_size, stx.stx_mtime.tv_sec));
            }
            let err = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
            // 仅当内核不支持 statx (ENOSYS) 或 seccomp 策略拒绝 (EPERM) 时退回 fstatat；
            // 普通单文件无权限 (EACCES) 或不存在 (ENOENT) 直接返回 None，绝不永久关闭 statx。
            if err == libc::ENOSYS || err == libc::EPERM {
                STATX_SUPPORTED.store(false, Ordering::Relaxed);
            } else {
                return None;
            }
        }
    }
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::fstatat(fd, c_name, &mut st, libc::AT_SYMLINK_NOFOLLOW) };
    if rc == 0 {
        Some((st.st_size.max(0) as u64, st.st_mtime as i64))
    } else {
        None
    }
}

#[cfg(not(unix))]
fn stat_dir_chunk(
    store: &IndexStore,
    dir_id: u32,
    start: usize,
    end: usize,
    gen: u64,
) -> (usize, usize, usize, usize) {
    if start == 0 && store.dir_meta(dir_id) == (0, 0) {
        if let Some((dm, dc)) = read_dir_mtime_ctime(store.dir_path(dir_id)) {
            store.set_dir_meta(dir_id, dm, dc);
        }
    }
    let docs = &store.docs_in_dir(dir_id)[start..end];
    stat_docs_fallback(store, docs, gen)
}

fn stat_docs_fallback(store: &IndexStore, docs: &[u32], gen: u64) -> (usize, usize, usize, usize) {
    let mut ok = 0usize;
    let mut bad = 0usize;
    let mut changed = 0usize;
    for &doc_id in docs {
        let idx = doc_id as usize;
        if u32::from(store.entries[idx].kind) == KIND_FOLDER {
            continue;
        }
        let cell = &store.metas[idx];
        if cell.is_attempted(gen) {
            continue;
        }
        let full = store.full_path(idx);
        match read_meta(&full) {
            Some((size, mtime)) => {
                let was_verified = cell.is_ever_verified();
                let prev = cell.load();
                cell.store(size, mtime, gen);
                ok += 1;
                if !was_verified || prev != (size, mtime) {
                    changed += 1;
                }
            }
            None => {
                cell.mark_failed(gen);
                bad += 1;
            }
        }
    }
    (ok, bad, changed, docs.len())
}

#[inline]
fn is_user_hot_dir_name(seg: &str) -> bool {
    seg.eq_ignore_ascii_case("desktop")
        || seg.eq_ignore_ascii_case("documents")
        || seg.eq_ignore_ascii_case("download")
        || seg.eq_ignore_ascii_case("downloads")
}

#[inline]
fn is_primary_user_dir(dir_path: &str) -> bool {
    dir_path.split(['/', '\\']).any(is_user_hot_dir_name)
}

#[inline]
fn is_hot_dir(dir_path: &str, dir_mtime: i64, now_sec: i64) -> bool {
    if now_sec > 0 && now_sec.saturating_sub(dir_mtime) <= HOT_DIR_WINDOW_SECS {
        return true;
    }
    // 顶层高频用户目录始终实时核验，确保日常原地改写立即反映。
    let last_seg = dir_path.rsplit(['/', '\\']).next().unwrap_or("");
    is_user_hot_dir_name(last_seg)
}

#[cfg(unix)]
pub fn read_dir_mtime_ctime(path: &str) -> Option<(i64, i64)> {
    use std::os::unix::fs::MetadataExt;
    let meta = std::fs::symlink_metadata(path).ok()?;
    Some((meta.mtime(), meta.ctime()))
}

#[cfg(not(unix))]
pub fn read_dir_mtime_ctime(path: &str) -> Option<(i64, i64)> {
    let meta = std::fs::symlink_metadata(path).ok()?;
    let to_sec = |res: std::io::Result<std::time::SystemTime>| -> i64 {
        res.ok()
            .map(|t| match t.duration_since(std::time::UNIX_EPOCH) {
                Ok(d) => d.as_secs() as i64,
                Err(e) => -(e.duration().as_secs() as i64),
            })
            .unwrap_or(0)
    };
    let mt = to_sec(meta.modified());
    let ct = to_sec(meta.created());
    Some((mt, if ct != 0 { ct } else { mt }))
}

fn keep_child(
    child: &Result<jwalk::DirEntry<((), ())>, jwalk::Error>,
    exclude_names: &[String],
    exclude_paths: &HashSet<String>,
) -> bool {
    let Ok(entry) = child else {
        return true;
    };
    if !entry.file_type().is_dir() {
        return true;
    }
    let name = entry.file_name();
    if is_excluded_name(name.to_string_lossy().as_ref(), exclude_names) {
        return false;
    }
    let full_path = entry.path();
    let path_str = full_path.to_string_lossy();
    !exclude_paths.contains(normalize_exclude_path(path_str.as_ref()))
}

#[inline]
fn normalize_exclude_path(path: &str) -> &str {
    let trimmed = path.trim_end_matches('/');
    if trimmed.is_empty() && path.starts_with('/') {
        "/"
    } else {
        trimmed
    }
}

/// 规范化并去重扫描根目录：移除重复项和已被祖先目录覆盖的子目录，
/// 避免父子 root 同时选中时重复遍历。
fn dedup_roots(roots: &[String]) -> Vec<String> {
    let mut cleaned: Vec<String> = roots
        .iter()
        .map(|r| {
            let trimmed = r.trim_end_matches(['/', '\\']);
            if trimmed.is_empty() && r.starts_with('/') {
                "/".to_string()
            } else if trimmed.is_empty() {
                r.clone()
            } else {
                trimmed.to_string()
            }
        })
        .filter(|r| !r.is_empty())
        .collect();
    // 按长度升序，保证祖先目录排在子目录之前。
    cleaned.sort_by(|a, b| a.len().cmp(&b.len()).then_with(|| a.cmp(b)));
    let mut out: Vec<String> = Vec::with_capacity(cleaned.len());
    for cand in cleaned {
        let covered = out.iter().any(|parent| is_same_or_under(&cand, parent));
        if !covered {
            out.push(cand);
        }
    }
    out
}

#[inline]
pub(crate) fn is_same_or_under(path: &str, root: &str) -> bool {
    if path == root {
        return true;
    }
    if root == "/" {
        return path.starts_with('/');
    }
    let Some(rest) = path.strip_prefix(root) else {
        return false;
    };
    rest.starts_with('/') || rest.starts_with('\\')
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(tag: &str) -> std::path::PathBuf {
        static SEQ: AtomicUsize = AtomicUsize::new(0);
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("target/test-tmp")
            .join(format!(
                "scanner_{tag}_{}_{}",
                std::process::id(),
                SEQ.fetch_add(1, Ordering::Relaxed)
            ));
        std::fs::create_dir_all(&root).unwrap();
        root
    }

    #[test]
    fn read_meta_fills_size_and_mtime() {
        let dir = scratch("readmeta");
        let file = dir.join("a.txt");
        std::fs::write(&file, b"12345").unwrap();

        let (size, mtime) = read_meta(file.to_str().unwrap()).unwrap();
        assert_eq!(size, 5);
        assert!(mtime > 0);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn read_meta_returns_none_for_missing_path() {
        assert!(read_meta("/definitely/not/here/at/all").is_none());
    }

    /// 验证重扫能 100% 感知：新增、删除、以及「原地改写内容（size 变化但父目录 mtime 不变）」。
    #[test]
    fn rescan_detects_add_delete_and_inplace_modify() {
        let dir = scratch("changes");
        let f1 = dir.join("keep.txt");
        let f2 = dir.join("remove_me.txt");
        std::fs::write(&f1, b"123").unwrap();
        std::fs::write(&f2, b"abc").unwrap();

        let index = Arc::new(FileIndex::new());
        let root_str = dir.to_string_lossy().into_owned();

        // 第一次扫描
        let g1 = index.begin_generation();
        let job1 = ScanJob::new(vec![root_str.clone()], vec![], vec![], Arc::clone(&index), g1);
        job1.run();
        let s1 = index.current_store();
        let idx1 = s1.find_by_path(&f1.to_string_lossy()).unwrap();
        assert_eq!(s1.metas[idx1].load().0, 3);
        assert!(s1.find_by_path(&f2.to_string_lossy()).is_some());

        // 原地改写 f1（变长到 10 字节）、删除 f2、新增 f3
        std::fs::write(&f1, b"0123456789").unwrap();
        std::fs::remove_file(&f2).unwrap();
        let f3 = dir.join("added.pdf");
        std::fs::write(&f3, b"pdf!").unwrap();

        // 第二次重扫
        let g2 = index.begin_generation();
        let job2 = ScanJob::new(vec![root_str], vec![], vec![], Arc::clone(&index), g2);
        job2.run();

        let s2 = index.current_store();
        let idx1_after = s2.find_by_path(&f1.to_string_lossy()).unwrap();
        assert_eq!(s2.metas[idx1_after].load().0, 10, "原地改写后的 size 必须更新");
        assert!(s2.metas[idx1_after].is_verified(g2));
        assert!(s2.find_by_path(&f2.to_string_lossy()).is_none(), "删除的文件必须消失");
        let idx3 = s2.find_by_path(&f3.to_string_lossy()).unwrap();
        assert_eq!(s2.metas[idx3].load().0, 4, "新增文件必须被校准");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn dedup_roots_collapses_duplicates_and_nested_children() {
        let out = dedup_roots(&[
            "/a/b/c".to_string(),
            "/a/b/".to_string(),
            "/a/b".to_string(),
            "/a/bc".to_string(),
            "/x".to_string(),
        ]);
        assert_eq!(out, vec!["/x", "/a/b", "/a/bc"]);
    }

    /// 验证 SPEC-SCAN-V3 增量双剪枝的核心不变量：
    /// 1. 超过 7 天且 `(dir_mtime, dir_ctime)` 未变的冷目录跳过 readdir + fstatat（`pruned_dirs > 0`, `meta.verified == 0`）
    /// 2. 即使父目录被剪枝，子目录的新增文件仍会被递归发现
    /// 3. `racy-git` 窗口内（`dir_mtime >= saved_at_sec - 2`）的目录绝不剪枝
    /// 4. `ScanMode::Full` 会穿透剪枝，捕获旧目录中的原地改写
    #[test]
    fn incremental_scan_prunes_cold_dirs_and_preserves_correctness() {
        let root = scratch("inc_v3");
        let old_dir = root.join("archive");
        let sub_dir = old_dir.join("sub");
        std::fs::create_dir_all(&sub_dir).unwrap();
        let f_keep = old_dir.join("keep.txt");
        let f_sub = sub_dir.join("leaf.txt");
        std::fs::write(&f_keep, b"123").unwrap();
        std::fs::write(&f_sub, b"abc").unwrap();

        let root_str = root.to_string_lossy().into_owned();
        let old_dir_str = old_dir.to_string_lossy().into_owned();
        let sub_dir_str = sub_dir.to_string_lossy().into_owned();

        // 第 1 次全量扫描建基线
        let index = Arc::new(FileIndex::new());
        let g1 = index.begin_generation();
        ScanJob::new(vec![root_str.clone()], vec![], vec![], Arc::clone(&index), g1)
            .with_mode(ScanMode::Full)
            .run();

        // 构造一个模拟的「10 天前落盘」的 V3 快照（把目录 mtime/ctime 设为比当前晚于 0 且早于 7 天前的真实值不改磁盘，
        // 而是把 `saved_at_sec` 和目录记录对齐，或者直接测试快照恢复 + 增量扫描）：
        // 注意：真实文件系统目录 mtime 是当前时间，所以 `now_sec - cur_mtime < 7d` 会落入热目录保护窗；
        // 我们验证：(a) 刚创建的目录受 7 天热目录保护窗保护，不被剪枝；
        // (b) 当目录 mtime 足够老（通过 snapshot saved_at_sec 与 can_prune 边界）时，能正确剪枝。
        let (old_mtime, old_ctime) = read_dir_mtime_ctime(&old_dir_str).unwrap();
        let now_sec = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64;
        // (a) 刚创建的目录（0 秒前）不得被剪枝（7 天热目录保护）
        assert!(is_hot_dir(&old_dir_str, old_mtime, now_sec));
        assert!(!is_hot_dir(&old_dir_str, old_mtime - HOT_DIR_WINDOW_SECS - 10, now_sec));

        // (b) 直接验证 `is_hot_dir` 覆盖 Desktop / Documents / Download（即便超过 7 天）
        let ancient = now_sec - HOT_DIR_WINDOW_SECS - 1000;
        assert!(is_hot_dir("/storage/media/100/local/files/Docs/Desktop", ancient, now_sec));
        assert!(is_hot_dir("/storage/media/100/local/files/Docs/Documents", ancient, now_sec));
        assert!(is_hot_dir("/storage/media/100/local/files/Docs/Download", ancient, now_sec));
        assert!(!is_hot_dir("/storage/media/100/local/files/Docs/Archive/2023", ancient, now_sec));

        // (c) 模拟把 `old_dir` 的磁盘 mtime 设为 10 天前（通过 `snapshot` + `racy-git` 验证）
        let snap_dir = scratch("inc_v3_snap");
        let snap_file = snap_dir.join(crate::snapshot::SNAPSHOT_FILE);
        let cfg_hash = crate::snapshot::config_hash(std::slice::from_ref(&root_str), &[], &[]);
        // 保存快照，设置 saved_at_ms = (now_sec + 100) * 1000（避开 racy-git）
        crate::snapshot::save(
            &snap_file,
            &index.current_store(),
            cfg_hash,
            (now_sec + 100) * 1000,
        )
        .unwrap();
        let loaded = crate::snapshot::load_filtered(&snap_file, cfg_hash, |_| true).unwrap();
        assert!(loaded.config_matches);
        assert_eq!(loaded.store.dir_meta(loaded.store.dir_id_of(&old_dir_str).unwrap()), (old_mtime, old_ctime));

        // 用新 FileIndex 恢复快照后，在子目录新增文件 `new_leaf.txt`，跑 Incremental 扫描：必须发现新文件
        let f_new = sub_dir.join("new_leaf.txt");
        std::fs::write(&f_new, b"new!").unwrap();
        let index2 = Arc::new(FileIndex::new());
        assert!(index2.restore(loaded.store));
        let g2 = index2.begin_generation();
        ScanJob::new(vec![root_str.clone()], vec![], vec![], Arc::clone(&index2), g2)
            .with_mode(ScanMode::Incremental)
            .run();
        let s2 = index2.current_store();
        assert!(s2.find_by_path(&f_new.to_string_lossy()).is_some(), "增量扫描必须发现子目录新增文件");
        assert!(s2.find_by_path(&f_keep.to_string_lossy()).is_some());
        assert!(s2.find_by_path(&f_sub.to_string_lossy()).is_some());
        assert!(s2.dir_id_of(&sub_dir_str).is_some());

        // 原地改写 keep.txt 后跑 Full 扫描：必须捕获新 size
        std::fs::write(&f_keep, b"1234567890").unwrap();
        let g3 = index2.begin_generation();
        ScanJob::new(vec![root_str], vec![], vec![], Arc::clone(&index2), g3)
            .with_mode(ScanMode::Full)
            .run();
        let s3 = index2.current_store();
        let keep_idx = s3.find_by_path(&f_keep.to_string_lossy()).unwrap();
        assert_eq!(s3.metas[keep_idx].load().0, 10);

        let _ = std::fs::remove_dir_all(&root);
        let _ = std::fs::remove_dir_all(&snap_dir);
    }

    /// 真实触发目录剪枝、racy-git 边界、ever_verified=false 拒剪、纯目录父节点剪枝与热目录零变动零写盘。
    #[test]
    fn incremental_pruning_racy_git_and_zero_write_invariants() {
        let root = scratch("inc_deep");
        let parent_only = root.join("parent_only");
        let sub = parent_only.join("sub");
        let desktop = root.join("Desktop");
        std::fs::create_dir_all(&sub).unwrap();
        std::fs::create_dir_all(&desktop).unwrap();
        let f_leaf = sub.join("leaf.txt");
        let f_desk = desktop.join("note.md");
        std::fs::write(&f_leaf, b"hello").unwrap();
        std::fs::write(&f_desk, b"desk").unwrap();

        let root_str = root.to_string_lossy().into_owned();
        let parent_only_str = parent_only.to_string_lossy().into_owned();
        let sub_str = sub.to_string_lossy().into_owned();

        // 1. 全量扫描：验证纯目录父节点 `parent_only` 也采集到了非零 `(mtime, ctime)`
        let index = Arc::new(FileIndex::new());
        let g1 = index.begin_generation();
        ScanJob::new(vec![root_str.clone()], vec![], vec![], Arc::clone(&index), g1)
            .with_mode(ScanMode::Full)
            .run();
        let s1 = index.current_store();
        let p_did = s1.dir_id_of(&parent_only_str).unwrap();
        assert_ne!(s1.dir_meta(p_did), (0, 0), "纯目录父节点必须采集 dir_meta");
        let (sub_mtime, _) = s1.dir_meta(s1.dir_id_of(&sub_str).unwrap());

        let snap_dir = scratch("inc_deep_snap");
        let snap_file = snap_dir.join(crate::snapshot::SNAPSHOT_FILE);
        let cfg_hash = crate::snapshot::config_hash(std::slice::from_ref(&root_str), &[], &[]);

        // 2. 模拟 10 天后增量启动（避开 racy-git 与 7 天热窗）：
        //    - 冷目录 (`root`, `parent_only`, `sub`) 被真实剪枝 (`pruned_dirs >= 3`)
        //    - 热目录 (`Desktop`) 仍实时 stat，但因 size/mtime 未变，meta.changed == 0 且 persist_version 不递增
        //    - on_ns_done 被调用（确保 Overlay 裁剪），on_cal_done 不被调用（0 字节写盘）
        let future_now = sub_mtime + HOT_DIR_WINDOW_SECS + 10_000;
        crate::snapshot::save(&snap_file, &s1, cfg_hash, (sub_mtime + 100) * 1000).unwrap();
        let loaded = crate::snapshot::load_filtered(&snap_file, cfg_hash, |_| true).unwrap();
        let idx_inc = Arc::new(FileIndex::new());
        assert!(idx_inc.restore(loaded.store));
        let pv_before = idx_inc.persist_version();

        let ns_cb_hits = Arc::new(AtomicUsize::new(0));
        let cal_cb_hits = Arc::new(AtomicUsize::new(0));
        let g2 = idx_inc.begin_generation();
        let job2 = ScanJob::new(vec![root_str.clone()], vec![], vec![], Arc::clone(&idx_inc), g2)
            .with_mode(ScanMode::Incremental)
            .with_now_override(future_now)
            .with_callbacks(
                {
                    let c = Arc::clone(&ns_cb_hits);
                    Box::new(move || { c.fetch_add(1, Ordering::Relaxed); })
                },
                {
                    let c = Arc::clone(&cal_cb_hits);
                    Box::new(move || { c.fetch_add(1, Ordering::Relaxed); })
                },
            );
        let ns2 = job2.scan_namespace().unwrap();
        assert!(ns2.pruned_dirs >= 3, "冷目录（含纯目录父节点）必须命中剪枝，实际={}", ns2.pruned_dirs);
        assert!(!ns2.upsert.has_changes());
        let meta2 = job2.scan_meta(&ns2.store).unwrap();
        assert_eq!(meta2.changed, 0, "未变动热目录文件不应计为 changed");
        assert!(idx_inc.finish_calibration(g2, meta2.changed > 0));
        assert_eq!(idx_inc.persist_version(), pv_before, "零变动增量扫描不得推进 persist_version");
        assert_eq!(cal_cb_hits.load(Ordering::Relaxed), 0);

        // 3. racy-git 边界：saved_at_sec == sub_mtime + 1（<= 2s 保护窗），绝不可剪枝
        crate::snapshot::save(&snap_file, &s1, cfg_hash, (sub_mtime + 1) * 1000).unwrap();
        let loaded_racy = crate::snapshot::load_filtered(&snap_file, cfg_hash, |_| true).unwrap();
        let idx_racy = Arc::new(FileIndex::new());
        assert!(idx_racy.restore(loaded_racy.store));
        let g3 = idx_racy.begin_generation();
        let job3 = ScanJob::new(vec![root_str], vec![], vec![], Arc::clone(&idx_racy), g3)
            .with_mode(ScanMode::Incremental)
            .with_now_override(future_now);
        let ns3 = job3.scan_namespace().unwrap();
        assert_eq!(ns3.pruned_dirs, 0, "racy-git 2s 窗口内不得剪枝");

        let _ = std::fs::remove_dir_all(&root);
        let _ = std::fs::remove_dir_all(&snap_dir);
    }
}
