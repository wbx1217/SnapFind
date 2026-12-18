use crate::blacklist::is_excluded_name;
use crate::file_kind::{classify_lower, KIND_FOLDER};
use crate::index::{FileIndex, UpsertStat};
use crate::model::{join_dir_name, split_parent_name, IndexBuilder, IndexStore};
use std::collections::{HashSet, VecDeque};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex};

/// 热目录时间窗口：最近 7 天内修改过的目录始终执行真实 `stat`，兜底捕获原地改写。
const HOT_DIR_WINDOW_SECS: i64 = 7 * 86_400;
/// `racy-git` 防同秒写入竞争窗口（秒）。
pub(crate) const RACY_GUARD_SECS: i64 = 2;

/// 目录时间戳落在扫描起点 racy 窗口内时写入的“不可剪枝”哨兵（P1-01）。
///
/// 全量扫描在 readdir 之后才采目录 mtime/ctime；若采到的时间已经接近/晚于扫描起点，
/// 就无法证明 readdir 与采样之间目录没有变化。哨兵永不等于真实目录时间戳，因此下次
/// 增量一定不会剪枝该目录；下次重新 readdir 后若时间已足够旧，才会写回真实时间戳。
pub const DIR_META_SENTINEL: (i64, i64) = (i64::MAX, i64::MAX);

/// 把“采样得到的目录时间戳”转换为可写入快照/新索引的值。
///
/// 仅当 mtime **且** ctime 都早于 `scan_started_sec - RACY_GUARD_SECS` 时才可信：
/// 任何在扫描期间发生的目录变更都会把 mtime/ctime 推到扫描起点之后或附近。
#[inline]
fn dir_meta_for_snapshot(mtime: i64, ctime: i64, scan_started_sec: i64) -> (i64, i64) {
    if scan_started_sec > 0 {
        let threshold = scan_started_sec.saturating_sub(RACY_GUARD_SECS);
        if mtime >= threshold || ctime >= threshold {
            return DIR_META_SENTINEL;
        }
    }
    (mtime, ctime)
}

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
    /// 本代扫描所用配置的指纹（由 engine 传入，与 `commit_namespace` 原子发布供快照落盘）。
    config_hash: u64,
    /// 本代扫描开始时的 Unix 秒时间戳（`scan_namespace` 入口写入），用于 P1-01 racy 判据。
    scan_started_sec: AtomicI64,
    /// 命名空间提交后的回调（立刻落盘，防止中途退出白扫）。
    on_namespace_done: Option<Box<dyn Fn() + Send + Sync>>,
    /// 全部元数据校准完成后的回调（补落一次带真实 size/mtime 的快照）。
    on_calibration_done: Option<Box<dyn Fn() + Send + Sync>>,
    /// 当常驻 `prev_store` 已释放 `dir_metas` 匿名堆时，由引擎按需从磁盘 `.meta` 读回的目录时间戳。
    prev_dir_metas: Option<Vec<(i64, i64)>>,
    #[cfg(test)]
    now_override: Option<i64>,
    /// 测试钩子：阶段 1 提交之后、阶段 2 校准之前执行（用于确定性构造阶段间变更/失败）。
    #[cfg(test)]
    between_hook: Option<Box<dyn Fn() + Send + Sync>>,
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
    pub walked_roots: usize,
    /// 已计入 `errors_walk` 的不可遍历根数量（避免 failedCount 把同一个根计数两次，P3）。
    pub failed_roots: usize,
    pub roots_total: usize,
    /// 增量阶段写回的目录时间戳与旧 store 不同（如 sentinel -> real），需推进 persist。
    pub dir_meta_changed: bool,
}

pub struct MetaStat {
    pub verified: usize,
    pub failed: usize,
    pub changed: usize,
    /// 校准阶段写回的目录 `(mtime, ctime)` 与旧值不同（哨兵/草稿 -> 真实），需推进 persist（P3）。
    pub dir_meta_changed: bool,
    pub elapsed_ms: u128,
    pub dir_sort_ms: u128,
    /// 失败条目的 `(raw_os_error, count)` 聚合统计（不含任何用户路径，严格遵守隐私红线）。
    pub fail_errnos: Vec<(i32, usize)>,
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
            config_hash: 0,
            scan_started_sec: AtomicI64::new(0),
            on_namespace_done: None,
            on_calibration_done: None,
            prev_dir_metas: None,
            #[cfg(test)]
            now_override: None,
            #[cfg(test)]
            between_hook: None,
        }
    }

    pub fn with_mode(mut self, mode: ScanMode) -> Self {
        self.mode = mode;
        self
    }

    /// 记录本代扫描所用配置指纹；命名空间提交时与 store 一起原子发布。
    pub fn with_config_hash(mut self, config_hash: u64) -> Self {
        self.config_hash = config_hash;
        self
    }

    /// 传入按需从磁盘 `.meta` 读回的旧代目录时间戳（常驻态释放 `dir_metas` 后使用）。
    pub fn with_prev_dir_metas(mut self, prev_dir_metas: Option<Vec<(i64, i64)>>) -> Self {
        self.prev_dir_metas = prev_dir_metas;
        self
    }

    #[cfg(test)]
    pub fn with_now_override(mut self, now_sec: i64) -> Self {
        self.now_override = Some(now_sec);
        self
    }

    #[cfg(test)]
    pub fn with_between_hook(mut self, hook: impl Fn() + Send + Sync + 'static) -> Self {
        self.between_hook = Some(Box::new(hook));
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

pub(crate) fn run(self) {
        lower_current_thread_priority();
        let mut guard = ScanGuard::new(&self.index, self.gen);
        let on_ns_done = self.on_namespace_done.as_ref();
        let on_cal_done = self.on_calibration_done.as_ref();

        // 阶段 1：readdir（或增量模式下的目录时间戳双剪枝）建紧凑命名空间。
        let prev_was_empty = self.index.is_empty();
        let Some(ns) = self.scan_namespace() else {
            return;
        };
        // P3：errors_walk 已包含硬失败的根，缺失根只统计既未走过也未硬失败的。
        let walk_failed = ns.errors_walk
            + ns
                .roots_total
                .saturating_sub(ns.walked_roots + ns.failed_roots);
        let walk_hard = ns.errors_walk;
        let walk_degraded = walk_hard > 0;
        // 在提交回调（落盘/裁剪 Overlay）之前先登记健康状态：
        // 遭遇不可读子树的扫描绝不能让 `save_snapshot` 写出不完整快照（P2-11）。
        self.index.report_scan_health(
            self.gen,
            walk_failed.min(u32::MAX as usize) as u32,
            partial_scan_message(walk_failed, 0),
            walk_degraded,
        );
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
        // 目录时间戳变化（如增量把 racy sentinel 写回真实值）只推进持久化版本，不改 revision。
        if ns.dir_meta_changed && !ns.upsert.has_changes() {
            self.index.bump_persist_version();
        }
        let ns_total = ns.total;
        let ns_has_changes = ns.upsert.has_changes() || ns.dir_meta_changed;
        // 立刻释放本地对 Owned `IndexStore` 的强引用，避免校准期间拖住异步落盘后的 Mapped 热切换内存释放。
        drop(ns);
        if let Some(cb) = on_ns_done {
            cb();
        }
        #[cfg(test)]
        if let Some(hook) = &self.between_hook {
            hook();
        }

        // 阶段 2：按目录聚合 + 热目录路径优先 + 跳过文件夹与已剪枝继承条目 + `statx`/`fstatat`。
        let Some(meta) = self.scan_meta() else {
            return;
        };
        if meta.fail_errnos.is_empty() {
            crate::log_info!(
                "meta gen={} verified={} changed={} failed={} (dir_sort={}ms) in {}ms",
                self.gen,
                meta.verified,
                meta.changed,
                meta.failed,
                meta.dir_sort_ms,
                meta.elapsed_ms
            );
        } else {
            crate::log_info!(
                "meta gen={} verified={} changed={} failed={} fail_errno={:?} (dir_sort={}ms) in {}ms",
                self.gen,
                meta.verified,
                meta.changed,
                meta.failed,
                meta.fail_errnos,
                meta.dir_sort_ms,
                meta.elapsed_ms
            );
        }

        let total_failed = walk_failed + meta.failed;
        self.index.report_scan_health(
            self.gen,
            total_failed.min(u32::MAX as usize) as u32,
            partial_scan_message(walk_failed, meta.failed),
            walk_degraded,
        );

        let meta_mutated = meta.changed > 0 || meta.dir_meta_changed;
        if self.index.finish_calibration(self.gen, meta_mutated) {
            guard.finished = true;
            crate::log_info!("scan gen={} done => {} entries", self.gen, self.index.len());
            // 仅当有真实变化的元数据或命名空间变动时补落快照；零变动增量启动 0 字节写盘。
            if ns_total > 0 && (meta_mutated || ns_has_changes || prev_was_empty) {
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

    /// 当前扫描的“现在”秒数；测试可用 `with_now_override` 固定，生产路径取系统时钟。
    fn scan_now_sec(&self) -> i64 {
        #[cfg(test)]
        if let Some(v) = self.now_override {
            return v;
        }
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_secs() as i64)
    }

    /// 阶段 1：只遍历目录树拿名字与类型，在本地 `IndexBuilder` 里零单条 malloc 构建紧凑存储，
    /// 保留旧索引的 `(size, mtime)` 草稿值，最后一次性原子切换。
    fn scan_namespace(&self) -> Option<NamespaceStat> {
        let started = std::time::Instant::now();
        // P1-01：记录扫描起点。全量扫描在阶段 2 才采目录时间戳，凡采样值落在
        // `[scan_started - racy, ..]` 的目录一律写不可剪枝哨兵，避免 readdir 之后的
        // 变更被下一次增量永久剪掉。
        let scan_started = self.scan_now_sec();
        self.scan_started_sec.store(scan_started, Ordering::Release);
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
        let mut walked_root_paths: Vec<String> = Vec::new();
        let mut failed_root_count = 0usize;
        let mut dir_meta_changed = false;
        let mut seen_count = 0usize;

        let normalized_roots = dedup_roots(&self.roots, &self.exclude_names, &exclude_paths);
        let mut pruned_dirs = 0usize;
        // 非 NotFound 的目录读取失败：保留旧子树，扫描标记为不完整（P2-11）。
        let mut failed_dirs: Vec<String> = Vec::new();
        let policy = RefreshPolicy::new(&self.roots, &self.exclude_names, &self.exclude_paths);

        // 增量快路径：满足 `ScanMode::Incremental` + 有效快照基线时，走 `plocate` 目录时间戳双剪枝。
        let use_incremental = self.mode == ScanMode::Incremental
            && !prev_store.is_empty()
            && prev_store.config_matches_snapshot
            && prev_store.saved_at_sec > 0;

        if use_incremental {
            let now_sec = scan_started;
            let mut initial_queue: VecDeque<(String, usize)> = VecDeque::new();
            for root in &normalized_roots {
                if self.is_stale() {
                    return None;
                }
                match std::fs::symlink_metadata(root) {
                    Ok(m) if m.is_dir() => initial_queue.push_back((root.clone(), 0)),
                    Ok(_) => {
                        errors.walk += 1;
                        failed_root_count += 1;
                        failed_dirs.push(root.clone());
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                    Err(_) => {
                        errors.walk += 1;
                        failed_root_count += 1;
                        failed_dirs.push(root.clone());
                    }
                }
            }

            if !initial_queue.is_empty() {
                struct IncQueueState {
                    pending: VecDeque<(String, usize)>,
                    active: usize,
                }
                struct IncBuilderState<'a> {
                    builder: &'a mut IndexBuilder,
                    stat: &'a mut UpsertStat,
                    errors: &'a mut ScanErrors,
                    walked_roots: &'a mut usize,
                    walked_root_paths: &'a mut Vec<String>,
                    failed_root_count: &'a mut usize,
                    failed_dirs: &'a mut Vec<String>,
                    pruned_dirs: &'a mut usize,
                    dir_meta_changed: &'a mut bool,
                }

                let q_lock = Mutex::new(IncQueueState {
                    pending: initial_queue,
                    active: 0,
                });
                let q_cv = Condvar::new();
                let b_lock = Mutex::new(IncBuilderState {
                    builder: &mut builder,
                    stat: &mut stat,
                    errors: &mut errors,
                    walked_roots: &mut walked_roots,
                    walked_root_paths: &mut walked_root_paths,
                    failed_root_count: &mut failed_root_count,
                    failed_dirs: &mut failed_dirs,
                    pruned_dirs: &mut pruned_dirs,
                    dir_meta_changed: &mut dir_meta_changed,
                });
                let stale_flag = AtomicBool::new(false);
                let seen_atomic = AtomicUsize::new(0);
                let workers = scan_workers();
                let prev_ref = &prev_store;
                let prev_dir_metas_ref = self.prev_dir_metas.as_deref();
                let exclude_names_ref = &exclude_names;
                let exclude_paths_ref = &exclude_paths;
                let gen = self.gen;

                std::thread::scope(|scope| {
                    for _ in 0..workers {
                        scope.spawn(|| {
                            lower_current_thread_priority();
                            let mut local_lower = String::with_capacity(128);
                            let mut next_children: Vec<(String, usize)> = Vec::new();
                            loop {
                                let (dir_path, depth) = {
                                    let mut q = q_lock.lock().unwrap();
                                    loop {
                                        if stale_flag.load(Ordering::Relaxed) {
                                            return;
                                        }
                                        if let Some(item) = q.pending.pop_front() {
                                            q.active += 1;
                                            break item;
                                        }
                                        if q.active == 0 {
                                            return;
                                        }
                                        q = q_cv.wait(q).unwrap();
                                    }
                                };

                                let is_root = depth == 0;
                                let seen = seen_atomic.fetch_add(1, Ordering::Relaxed) + 1;
                                if (seen & 0xFF) == 0 && self.is_stale() {
                                    stale_flag.store(true, Ordering::Relaxed);
                                    let mut q = q_lock.lock().unwrap();
                                    q.active -= 1;
                                    q_cv.notify_all();
                                    return;
                                }

                                next_children.clear();
                                let prev_did = prev_ref.dir_id_of(&dir_path);
                                let prev_meta = prev_did.map(|pd| {
                                    if let Some(loaded) = prev_dir_metas_ref {
                                        loaded.get(pd as usize).copied().unwrap_or((0, 0))
                                    } else {
                                        prev_ref.dir_meta(pd)
                                    }
                                });

                                // 单次 open(dir) + fstat(fd)（Unix/OHOS），避免每目录两次全路径解析。
                                match open_dir_with_meta(&dir_path) {
                                    Err(kind) if kind == std::io::ErrorKind::NotFound => {}
                                    Err(_) => {
                                        let mut st = b_lock.lock().unwrap();
                                        st.errors.walk += 1;
                                        if is_root {
                                            *st.failed_root_count += 1;
                                        }
                                        st.failed_dirs.push(dir_path);
                                    }
                                    Ok(opened) => {
                                        let (cur_mtime, cur_ctime) = opened.meta;
                                        let (stored_m, stored_c) =
                                            dir_meta_for_snapshot(cur_mtime, cur_ctime, scan_started);
                                        let meta_changed_here =
                                            prev_meta.is_some_and(|pm| pm != (stored_m, stored_c));

                                        let can_prune = prev_did.and_then(|pd| {
                                            let (pm, pc) = prev_meta.unwrap_or((0, 0));
                                            let same_ts =
                                                pm != 0 && pm == cur_mtime && pc == cur_ctime;
                                            let safe_racy = cur_mtime
                                                < prev_ref.saved_at_sec - RACY_GUARD_SECS
                                                && cur_ctime
                                                    < prev_ref.saved_at_sec - RACY_GUARD_SECS;
                                            let hot = is_hot_dir(&dir_path, cur_mtime, now_sec);
                                            if same_ts
                                                && safe_racy
                                                && !hot
                                                && prev_ref.dir_all_files_ever_verified(pd)
                                            {
                                                Some(pd)
                                            } else {
                                                None
                                            }
                                        });

                                        if let Some(pd) = can_prune {
                                            // 命中剪枝：直接关闭 fd，零 readdir！
                                            drop(opened);
                                            let mut clamped_here = 0usize;
                                            for &doc_id in prev_ref.docs_in_dir(pd) {
                                                let idx = doc_id as usize;
                                                if u32::from(prev_ref.entries[idx].kind) == KIND_FOLDER
                                                {
                                                    if depth + 1 >= MAX_SCAN_DEPTH {
                                                        clamped_here += 1;
                                                    } else {
                                                        next_children.push((
                                                            join_dir_name(
                                                                &dir_path,
                                                                prev_ref.name(idx),
                                                            ),
                                                            depth + 1,
                                                        ));
                                                    }
                                                }
                                            }
                                            let mut st_guard = b_lock.lock().unwrap();
                                            let st = &mut *st_guard;
                                            let new_dir_id = st.builder.intern_dir(&dir_path);
                                            st.builder.set_dir_meta(new_dir_id, stored_m, stored_c);
                                            if meta_changed_here {
                                                *st.dir_meta_changed = true;
                                            }
                                            if is_root {
                                                *st.walked_roots += 1;
                                                st.walked_root_paths.push(dir_path.clone());
                                                register_root_entry(
                                                    st.builder, &dir_path, prev_ref, gen, st.stat,
                                                );
                                            }
                                            *st.pruned_dirs += 1;
                                            st.errors.depth_clamped += clamped_here;
                                            for &doc_id in prev_ref.docs_in_dir(pd) {
                                                let idx = doc_id as usize;
                                                let name = prev_ref.name(idx);
                                                let kind = u32::from(prev_ref.entries[idx].kind);
                                                let (s, m) = prev_ref.metas.load(idx);
                                                if st.builder.push_in_dir_inherited(
                                                    new_dir_id, name, kind, s, m, gen,
                                                ) {
                                                    st.stat.unchanged += 1;
                                                }
                                            }
                                        } else {
                                            // 未命中剪枝：复用已打开的 fd 直接读取目录项（锁外 I/O）。
                                            match opened.read_entries(&dir_path) {
                                                Err(kind)
                                                    if kind == std::io::ErrorKind::NotFound => {}
                                                Err(_) => {
                                                    let mut st = b_lock.lock().unwrap();
                                                    st.errors.walk += 1;
                                                    if is_root {
                                                        *st.failed_root_count += 1;
                                                    }
                                                    st.failed_dirs.push(dir_path);
                                                }
                                                Ok((entries_out, walk_errs, non_utf8_errs)) => {
                                                    let mut clamped_here = 0usize;
                                                    // 预过滤与分类在锁外完成，锁内只做纯内存写入。
                                                    let mut prepared: Vec<(String, u32, bool)> =
                                                        Vec::with_capacity(entries_out.len());
                                                    for (name_str, is_dir) in entries_out {
                                                        if name_str.is_empty()
                                                            || name_str.starts_with('.')
                                                        {
                                                            continue;
                                                        }
                                                        if is_dir {
                                                            if is_excluded_name(
                                                                &name_str,
                                                                exclude_names_ref,
                                                            ) {
                                                                continue;
                                                            }
                                                            let child_full = join_dir_name(
                                                                &dir_path, &name_str,
                                                            );
                                                            if !exclude_paths_ref.is_empty()
                                                                && exclude_paths_ref.contains(
                                                                    normalize_exclude_path(
                                                                        &child_full,
                                                                    ),
                                                                )
                                                            {
                                                                continue;
                                                            }
                                                            if depth + 1 >= MAX_SCAN_DEPTH {
                                                                clamped_here += 1;
                                                            } else {
                                                                next_children
                                                                    .push((child_full, depth + 1));
                                                            }
                                                            prepared.push((
                                                                name_str,
                                                                KIND_FOLDER,
                                                                true,
                                                            ));
                                                        } else {
                                                            local_lower.clear();
                                                            local_lower.push_str(&name_str);
                                                            local_lower.make_ascii_lowercase();
                                                            let kind = classify_lower(&local_lower);
                                                            prepared.push((name_str, kind, false));
                                                        }
                                                    }

                                                    let mut st_guard = b_lock.lock().unwrap();
                                                    let st = &mut *st_guard;
                                                    let new_dir_id =
                                                        st.builder.intern_dir(&dir_path);
                                                    st.builder.set_dir_meta(
                                                        new_dir_id, stored_m, stored_c,
                                                    );
                                                    if meta_changed_here {
                                                        *st.dir_meta_changed = true;
                                                    }
                                                    st.errors.walk += walk_errs;
                                                    st.errors.non_utf8 += non_utf8_errs;
                                                    st.errors.depth_clamped += clamped_here;
                                                    if is_root {
                                                        *st.walked_roots += 1;
                                                        st.walked_root_paths
                                                            .push(dir_path.clone());
                                                        register_root_entry(
                                                            st.builder, &dir_path, prev_ref, gen,
                                                            st.stat,
                                                        );
                                                    }
                                                    for (name_str, kind, is_dir) in prepared {
                                                        if is_dir {
                                                            let (draft_mtime, prev_kind) =
                                                                match prev_did.and_then(|pid| {
                                                                    prev_ref
                                                                        .lookup_meta_by_dir_id(
                                                                            pid, &name_str,
                                                                        )
                                                                }) {
                                                                    Some((ok, _, m)) => {
                                                                        (m, Some(ok))
                                                                    }
                                                                    None => (0, None),
                                                                };
                                                            if st.builder.push_in_dir_inherited(
                                                                new_dir_id,
                                                                &name_str,
                                                                KIND_FOLDER,
                                                                0,
                                                                draft_mtime,
                                                                gen,
                                                            ) {
                                                                match prev_kind {
                                                                    Some(ok)
                                                                        if u32::from(ok)
                                                                            == KIND_FOLDER =>
                                                                    {
                                                                        st.stat.unchanged += 1
                                                                    }
                                                                    Some(_) => {
                                                                        st.stat.updated += 1
                                                                    }
                                                                    None => st.stat.added += 1,
                                                                }
                                                            }
                                                        } else {
                                                            let (
                                                                draft_size,
                                                                draft_mtime,
                                                                prev_verified,
                                                                existed_kind,
                                                            ) = match prev_did.and_then(|pid| {
                                                                prev_ref.find_in_dir(pid, &name_str)
                                                            }) {
                                                                Some(idx) => {
                                                                    let (s, m) =
                                                                        prev_ref.metas.load(idx);
                                                                    (
                                                                        s,
                                                                        m,
                                                                        prev_ref
                                                                            .metas
                                                                            .is_ever_verified(idx),
                                                                        Some(
                                                                            prev_ref.entries[idx]
                                                                                .kind,
                                                                        ),
                                                                    )
                                                                }
                                                                None => (0, 0, false, None),
                                                            };
                                                            if !st.builder.push_in_dir_restored(
                                                                new_dir_id,
                                                                &name_str,
                                                                kind,
                                                                draft_size,
                                                                draft_mtime,
                                                                prev_verified,
                                                            ) {
                                                                continue;
                                                            }
                                                            match existed_kind {
                                                                Some(ok)
                                                                    if u32::from(ok) == kind =>
                                                                {
                                                                    st.stat.unchanged += 1
                                                                }
                                                                Some(_) => st.stat.updated += 1,
                                                                None => st.stat.added += 1,
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }

                                let mut q = q_lock.lock().unwrap();
                                for child in next_children.drain(..) {
                                    q.pending.push_back(child);
                                }
                                q.active -= 1;
                                if !q.pending.is_empty() || q.active == 0 {
                                    q_cv.notify_all();
                                }
                            }
                        });
                    }
                });

                if stale_flag.load(Ordering::Relaxed) || self.is_stale() {
                    return None;
                }
            }
        } else {
            for root in &normalized_roots {
                if self.is_stale() {
                    return None;
                }
                let root_path = Path::new(root);
                // 只有 root 的 read_dir 真正成功才计为 walked root（P2-11）；
                // 非 NotFound 失败保留旧子树，NotFound 视为根已不存在。
                let precheck = match std::fs::symlink_metadata(root_path) {
                    Ok(m) if m.is_dir() => std::fs::read_dir(root_path).map(|rd| drop(rd)),
                    Ok(_) => Err(std::io::Error::from(std::io::ErrorKind::NotADirectory)),
                    Err(e) => Err(e),
                };
                match precheck {
                    Ok(()) => {}
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
                    Err(_) => {
                        errors.walk += 1;
                        failed_root_count += 1;
                        failed_dirs.push(root.clone());
                        continue;
                    }
                }
                walked_roots += 1;
                walked_root_paths.push(root.clone());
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
                    let walk_entry = match walk_result {
                        Ok(entry) => entry,
                        Err(err) => {
                            let missing = err
                                .io_error()
                                .is_some_and(|e| e.kind() == std::io::ErrorKind::NotFound);
                            if !missing {
                                errors.walk += 1;
                                let failed_path = err
                                    .path()
                                    .and_then(|p| p.to_str())
                                    .map(str::to_string)
                                    .or_else(|| (err.depth() == 0).then(|| root.clone()));
                                if let Some(path_str) = failed_path {
                                    failed_dirs.push(path_str);
                                }
                            }
                            continue;
                        }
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
                    // jwalk 把 read_dir 错误挂在目录条目自身的 `read_children.error` 上
                    // （而不是作为 Err 迭代项返回）：必须显式检查，否则 EACCES/EIO 会被
                    // 当成“空目录”并清空旧子树（P2-11）。
                    if let Some(rc) = &walk_entry.read_children {
                        if let Some(err) = rc.error() {
                            let missing = err
                                .io_error()
                                .is_some_and(|e| e.kind() == std::io::ErrorKind::NotFound);
                            if missing {
                                // 目录在父目录 readdir 后消失：不保留该目录条目。
                                continue;
                            }
                            errors.walk += 1;
                            failed_dirs.push(path_str.to_string());
                        }
                    }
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

        // P2-11：对不可读目录保留旧子树，绝不把一次 EACCES/EIO 当成“整棵子树已删除”。
        // 只把「本轮真正走过且没有记录失败」的 root 当作接管子树的新结果；
        // 根级 jwalk 失败也会进入 failed_dirs，其旧数据仍需由 graft 保留。
        let graft_walked_roots: Vec<String> = walked_root_paths
            .iter()
            .filter(|r| !failed_dirs.iter().any(|f| f == *r))
            .cloned()
            .collect();
        for dir in &failed_dirs {
            stat.unchanged += graft_old_subtree(
                &prev_store,
                &mut builder,
                dir,
                &policy,
                &graft_walked_roots,
            );
        }

        if self.is_stale() {
            return None;
        }
        let roots_total = normalized_roots.len();
        if walked_roots == 0 && roots_total > 0 {
            // P3：已被硬错误计入 errors.walk 的根不能再用 roots_total - walked_roots 重复计数。
            let missing = roots_total.saturating_sub(walked_roots + failed_root_count);
            let failed = (errors.walk + missing).max(1);
            let msg = format!(
                "all roots failed: 0/{} scan roots readable ({} failures)",
                roots_total, failed
            );
            crate::log_info!(
                "namespace gen={} aborted: no walkable root (skipped={})",
                self.gen,
                errors.walk
            );
            self.index
                .report_scan_health(self.gen, failed.min(u32::MAX as usize) as u32, msg, true);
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

        let _published = self.index.commit_namespace_with_config(
            self.gen,
            new_store,
            changed,
            self.config_hash,
        )?;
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
            walked_roots,
            failed_roots: failed_root_count,
            roots_total,
            dir_meta_changed,
        })
    }

    /// 阶段 2：按目录聚合 + 热目录优先 + `open(dir)` + `fstatat(dir_fd, rel_name)`。
    ///
    /// 实测（hmdfs 50k 文件 / 1728 目录）：
    /// - 旧版全路径 `lstat_par2`：25.22 µs/op（乱序冷态 41.49 µs/op）
    /// - 新版 `fstatat_dir_fd_par2`：7.43 µs/op（快 **3.4x ~ 5.6x**）
    fn scan_meta(&self) -> Option<MetaStat> {
        let started = std::time::Instant::now();
        let scan_started = self.scan_started_sec.load(Ordering::Acquire);
        let (store, store_gen) = self.index.store_with_gen();
        if store_gen != self.gen {
            return None;
        }
        let dir_count = store.dir_count();
        if dir_count == 0 {
            return Some(MetaStat {
                verified: 0,
                failed: 0,
                changed: 0,
                dir_meta_changed: false,
                elapsed_ms: 0,
                dir_sort_ms: 0,
                fail_errnos: Vec::new(),
            });
        }
        // P3：目录时间戳回写（草稿/哨兵 -> 真实）是否发生；完成校准需据此推进 persist。
        let dir_meta_dirty = AtomicBool::new(false);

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
                    && !store.metas.is_attempted(idx, gen)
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
                        let (sm, sc) = dir_meta_for_snapshot(dm, dc, scan_started);
                        if (sm, sc) != (0, 0) {
                            dir_meta_dirty.store(true, Ordering::Relaxed);
                        }
                        store.set_dir_meta(d as u32, sm, sc);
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
                dir_meta_changed: dir_meta_dirty.load(Ordering::Relaxed),
                elapsed_ms: started.elapsed().as_millis(),
                dir_sort_ms,
                fail_errnos: Vec::new(),
            });
        }
        // 规划完任务块即释放 Owned 强引用，worker 线程会在热切换完成后自动切到 Mapped store。
        drop(store);

        // 常驻 worker 按热序消费任务块：每块 open 一次 dir_fd，子项零分配 `fstatat`。
        let next_idx = AtomicUsize::new(0);
        let verified = AtomicUsize::new(0);
        let failed = AtomicUsize::new(0);
        let changed = AtomicUsize::new(0);
        let done_acc = AtomicUsize::new(0);
        let hot_notified = AtomicBool::new(false);
        let fail_errnos: Mutex<Vec<(i32, usize)>> = Mutex::new(Vec::new());
        let gen = self.gen;

        std::thread::scope(|s| {
            for _ in 0..workers.min(tasks.len()) {
                s.spawn(|| {
                    let (mut cur_store, init_gen) = self.index.store_with_gen();
                    if init_gen != gen {
                        return;
                    }
                    let mut local_ticks: usize = 0;
                    loop {
                        if self.is_stale() {
                            break;
                        }
                        // 在热切换为 Mapped 前每 16 块刷新一次 store 引用；
                        // 通过 `store_with_gen()` 原子校验代数，杜绝跨代重扫导致 dir_id 越界。
                        if !cur_store.is_mapped() && (local_ticks & 15) == 0 {
                            let (next_store, next_gen) = self.index.store_with_gen();
                            if next_gen != gen {
                                break;
                            }
                            cur_store = next_store;
                        }
                        local_ticks = local_ticks.wrapping_add(1);
                        let pos = next_idx.fetch_add(1, Ordering::Relaxed);
                        if pos >= tasks.len() {
                            break;
                        }
                        let (dir_id, start, end) = tasks[pos];
                        let (ok, bad, chg, total_chunk) = stat_dir_chunk(
                            &cur_store,
                            dir_id,
                            start,
                            end,
                            gen,
                            scan_started,
                            &dir_meta_dirty,
                            &fail_errnos,
                        );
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
                    }
                });
            }
        });

        if self.is_stale() {
            return None;
        }
        let mut errnos = fail_errnos.into_inner().unwrap_or_default();
        errnos.sort_unstable_by_key(|&(code, _)| code);
        Some(MetaStat {
            verified: verified.into_inner(),
            failed: failed.into_inner(),
            changed: changed.into_inner(),
            dir_meta_changed: dir_meta_dirty.load(Ordering::Relaxed),
            elapsed_ms: started.elapsed().as_millis(),
            dir_sort_ms,
            fail_errnos: errnos,
        })
    }
}

/// 部分失败时的可展示错误摘要；成功扫描返回空串。
fn partial_scan_message(walk_failed: usize, meta_failed: usize) -> String {
    let total = walk_failed + meta_failed;
    if total == 0 {
        return String::new();
    }
    format!("partial scan: {total} failed (dirs {walk_failed}, stat {meta_failed})")
}

/// 注册扫描根自身条目（与 jwalk depth=0 的 folder 条目保持一致）。
fn register_root_entry(
    builder: &mut IndexBuilder,
    root: &str,
    prev_store: &IndexStore,
    gen: u64,
    stat: &mut UpsertStat,
) {
    let (root_parent, root_name) = split_parent_name(root);
    if root_name.is_empty() {
        return;
    }
    let prev = prev_store.find_by_path(root);
    let draft_mtime = prev
        .map(|idx| prev_store.metas.load(idx).1)
        .unwrap_or(0);
    let rpid = builder.intern_dir(root_parent);
    if builder.push_in_dir_inherited(rpid, root_name, KIND_FOLDER, 0, draft_mtime, gen) {
        match prev {
            Some(idx) if u32::from(prev_store.entries[idx].kind) == KIND_FOLDER => {
                stat.unchanged += 1
            }
            Some(_) => stat.updated += 1,
            None => stat.added += 1,
        }
    }
}

/// 把 `prev_store` 中 `path` 自身（若存在）及其整棵子树按原元数据恢复到 `builder`。
/// 用于 P2-11：不可读目录/根目录绝不因一次读取失败而清空旧索引。
///
/// P2-5：graft 只恢复“本次没能读到”的旧数据，必须服从当前配置与新一代已走过的嵌套 root：
/// - 位于本轮成功走过的嵌套 root 之下的旧条目一律不 graft（交给新遍历结果，避免旧/已删除条目回流）；
/// - 按当前 roots / excludePaths / excludeNames / 隐藏规则过滤被 graft 的目录与条目。
fn graft_old_subtree(
    prev_store: &IndexStore,
    builder: &mut IndexBuilder,
    path: &str,
    policy: &RefreshPolicy,
    walked_roots: &[String],
) -> usize {
    let mut grafted = 0usize;
    let under_walked_nested_root = |entry_path: &str| -> bool {
        walked_roots.iter().any(|root| {
            // 只有位于失败路径内部、且本轮真正走过的 root 才接管该子树。
            root != path && is_same_or_under(root, path) && is_same_or_under(entry_path, root)
        })
    };
    if let Some(idx) = prev_store.find_by_path(path) {
        let (parent_dir, name) = split_parent_name(path);
        let kind = prev_store.kind(idx);
        let allowed = if kind == KIND_FOLDER {
            policy.allows_dir(path)
        } else {
            !name.is_empty() && policy.allows_entry(parent_dir, name, false)
        };
        if !name.is_empty() && allowed && !under_walked_nested_root(path) {
            let (size, mtime) = prev_store.metas.load(idx);
            let pid = builder.intern_dir(parent_dir);
            if builder.push_in_dir_restored(
                pid,
                name,
                kind,
                size,
                mtime,
                prev_store.metas.is_ever_verified(idx),
            ) {
                grafted += 1;
            }
        }
    }
    for d in 0..prev_store.dir_count() {
        let dir_path = prev_store.dir_path(d as u32);
        if !is_same_or_under(dir_path, path) || under_walked_nested_root(dir_path) {
            continue;
        }
        if !policy.allows_dir(dir_path) {
            continue;
        }
        let pid = builder.intern_dir(dir_path);
        for &doc_id in prev_store.docs_in_dir(d as u32) {
            let idx = doc_id as usize;
            let name = prev_store.name(idx);
            let full = join_dir_name(dir_path, name);
            if under_walked_nested_root(&full) {
                continue;
            }
            let kind = prev_store.kind(idx);
            if !policy.allows_entry(dir_path, name, kind == KIND_FOLDER) {
                continue;
            }
            let (size, mtime) = prev_store.metas.load(idx);
            if builder.push_in_dir_restored(
                pid,
                name,
                kind,
                size,
                mtime,
                prev_store.metas.is_ever_verified(idx),
            ) {
                grafted += 1;
            }
        }
    }
    grafted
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

#[cfg(test)]
pub fn read_meta(path: &str) -> Option<(u64, i64)> {
    read_meta_result(path).ok()
}

fn record_fail_errno(bucket: &Mutex<Vec<(i32, usize)>>, code: i32) {
    if let Ok(mut guard) = bucket.lock() {
        if let Some((_, count)) = guard.iter_mut().find(|(c, _)| *c == code) {
            *count += 1;
        } else if guard.len() < 8 {
            guard.push((code, 1));
        }
    }
}

/// 对单个目录切片 `docs[start..end]` 执行 `fstatat(dir_fd, rel_name)`（Unix/OHOS）或回退全路径 stat。
/// 若父目录无 `open` 权限（例如授权根目录自身的父目录），自动回退全路径 `read_meta`，避免误判为失败。
#[cfg(unix)]
#[allow(clippy::too_many_arguments)]
fn stat_dir_chunk(
    store: &IndexStore,
    dir_id: u32,
    start: usize,
    end: usize,
    gen: u64,
    scan_started: i64,
    dir_meta_dirty: &AtomicBool,
    fail_errnos: &Mutex<Vec<(i32, usize)>>,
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
        return stat_docs_fallback(store, docs, gen, fail_errnos);
    };
    let fd = dir_file.as_raw_fd();
    // 复用已打开的 dir_fd 免费采集一次 `(dir_mtime, dir_ctime)` 写回目录表，供 Snapshot V3 下次增量剪枝使用。
    if start == 0 && store.dir_meta(dir_id) == (0, 0) {
        let mut dst: libc::stat = unsafe { std::mem::zeroed() };
        if unsafe { libc::fstat(fd, &mut dst) } == 0 {
            let (sm, sc) =
                dir_meta_for_snapshot(dst.st_mtime as i64, dst.st_ctime as i64, scan_started);
            if (sm, sc) != (0, 0) {
                dir_meta_dirty.store(true, Ordering::Relaxed);
            }
            store.set_dir_meta(dir_id, sm, sc);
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
        if store.metas.is_attempted(idx, gen) {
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
            Err(-1)
        };

        match stat_res {
            Ok((size, mtime)) => {
                let was_verified = store.metas.is_ever_verified(idx);
                let prev = store.metas.load(idx);
                store.metas.store(idx, size, mtime, gen);
                ok += 1;
                if !was_verified || prev != (size, mtime) {
                    changed += 1;
                }
            }
            Err(errno) => {
                store.metas.mark_failed(idx, gen);
                record_fail_errno(fail_errnos, errno);
                // ELOOP（循环符号链接）属于文件系统固有异常而非权限/读取故障，不计入界面「未索引 N 项」告警。
                if errno != libc::ELOOP {
                    bad += 1;
                }
            }
        }
    }
    (ok, bad, changed, docs.len())
}

#[cfg(unix)]
#[inline]
fn stat_at_fast(fd: libc::c_int, c_name: *const libc::c_char) -> Result<(u64, i64), i32> {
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
                return Ok((stx.stx_size, stx.stx_mtime.tv_sec));
            }
            let err = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
            // 内核不支持 statx (ENOSYS) 或 seccomp 策略拒绝 (EPERM) 时全局退回 fstatat；
            // EINVAL / EOPNOTSUPP 仅本次尝试 fstatat 兜底；EACCES/ENOENT 直接返回错误码。
            if err == libc::ENOSYS || err == libc::EPERM {
                STATX_SUPPORTED.store(false, Ordering::Relaxed);
            } else if err != libc::EINVAL && err != libc::EOPNOTSUPP {
                return Err(err);
            }
        }
    }
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::fstatat(fd, c_name, &mut st, libc::AT_SYMLINK_NOFOLLOW) };
    if rc == 0 {
        Ok((st.st_size.max(0) as u64, st.st_mtime as i64))
    } else {
        Err(std::io::Error::last_os_error().raw_os_error().unwrap_or(-1))
    }
}

#[cfg(not(unix))]
#[allow(clippy::too_many_arguments)]
fn stat_dir_chunk(
    store: &IndexStore,
    dir_id: u32,
    start: usize,
    end: usize,
    gen: u64,
    scan_started: i64,
    dir_meta_dirty: &AtomicBool,
    fail_errnos: &Mutex<Vec<(i32, usize)>>,
) -> (usize, usize, usize, usize) {
    if start == 0 && store.dir_meta(dir_id) == (0, 0) {
        if let Some((dm, dc)) = read_dir_mtime_ctime(store.dir_path(dir_id)) {
            let (sm, sc) = dir_meta_for_snapshot(dm, dc, scan_started);
            if (sm, sc) != (0, 0) {
                dir_meta_dirty.store(true, Ordering::Relaxed);
            }
            store.set_dir_meta(dir_id, sm, sc);
        }
    }
    let docs = &store.docs_in_dir(dir_id)[start..end];
    stat_docs_fallback(store, docs, gen, fail_errnos)
}

fn stat_docs_fallback(
    store: &IndexStore,
    docs: &[u32],
    gen: u64,
    fail_errnos: &Mutex<Vec<(i32, usize)>>,
) -> (usize, usize, usize, usize) {
    let mut ok = 0usize;
    let mut bad = 0usize;
    let mut changed = 0usize;
    for &doc_id in docs {
        let idx = doc_id as usize;
        if u32::from(store.entries[idx].kind) == KIND_FOLDER {
            continue;
        }
        if store.metas.is_attempted(idx, gen) {
            continue;
        }
        let full = store.full_path(idx);
        match std::fs::symlink_metadata(&full) {
            Ok(meta) => {
                let size = meta.len();
                let mtime = meta
                    .modified()
                    .ok()
                    .map(|t| match t.duration_since(std::time::UNIX_EPOCH) {
                        Ok(d) => d.as_secs() as i64,
                        Err(e) => -(e.duration().as_secs() as i64),
                    })
                    .unwrap_or(0);
                let was_verified = store.metas.is_ever_verified(idx);
                let prev = store.metas.load(idx);
                store.metas.store(idx, size, mtime, gen);
                ok += 1;
                if !was_verified || prev != (size, mtime) {
                    changed += 1;
                }
            }
            Err(e) => {
                store.metas.mark_failed(idx, gen);
                let code = e.raw_os_error().unwrap_or(-1);
                record_fail_errno(fail_errnos, code);
                #[cfg(unix)]
                let is_eloop = code == libc::ELOOP;
                #[cfg(not(unix))]
                let is_eloop = false;
                if !is_eloop {
                    bad += 1;
                }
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
pub(crate) fn read_dir_mtime_ctime_result(path: &str) -> Result<(i64, i64), std::io::ErrorKind> {
    use std::os::unix::fs::MetadataExt;
    let meta = std::fs::symlink_metadata(path).map_err(|e| e.kind())?;
    Ok((meta.mtime(), meta.ctime()))
}

#[cfg(unix)]
pub fn read_dir_mtime_ctime(path: &str) -> Option<(i64, i64)> {
    read_dir_mtime_ctime_result(path).ok()
}

#[cfg(not(unix))]
pub(crate) fn read_dir_mtime_ctime_result(path: &str) -> Result<(i64, i64), std::io::ErrorKind> {
    let meta = std::fs::symlink_metadata(path).map_err(|e| e.kind())?;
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
    Ok((mt, if ct != 0 { ct } else { mt }))
}

#[cfg(not(unix))]
pub fn read_dir_mtime_ctime(path: &str) -> Option<(i64, i64)> {
    read_dir_mtime_ctime_result(path).ok()
}

/// 单 fd 目录句柄：Unix/OHOS 上用一次 `open(dir)` + `fstat(fd)` 同时拿到 `(mtime, ctime)`，
/// 剪枝命中直接 `close(fd)`，未命中则复用同一 `fd` 走 `fdopendir` + `readdir`（单次路径解析）。
#[cfg(unix)]
struct OpenedDir {
    file: std::fs::File,
    meta: (i64, i64),
}

#[cfg(unix)]
fn open_dir_with_meta(path: &str) -> Result<OpenedDir, std::io::ErrorKind> {
    use std::os::unix::fs::OpenOptionsExt;
    use std::os::unix::io::AsRawFd;

    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NONBLOCK | libc::O_NOFOLLOW)
        .open(path)
        .map_err(|e| e.kind())?;
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::fstat(file.as_raw_fd(), &mut st) };
    if rc != 0 {
        return Err(std::io::Error::last_os_error().kind());
    }
    Ok(OpenedDir {
        file,
        meta: (st.st_mtime as i64, st.st_ctime as i64),
    })
}

#[cfg(unix)]
impl OpenedDir {
    fn read_entries(self, _dir_path: &str) -> Result<(Vec<(String, bool)>, usize, usize), std::io::ErrorKind> {
        use std::ffi::CStr;
        use std::os::unix::io::IntoRawFd;

        struct DirGuard(*mut libc::DIR);
        impl Drop for DirGuard {
            fn drop(&mut self) {
                unsafe {
                    libc::closedir(self.0);
                }
            }
        }

        let fd = self.file.into_raw_fd();
        let dirp = unsafe { libc::fdopendir(fd) };
        if dirp.is_null() {
            let kind = std::io::Error::last_os_error().kind();
            unsafe {
                libc::close(fd);
            }
            return Err(kind);
        }
        let guard = DirGuard(dirp);
        let dir_fd = unsafe { libc::dirfd(guard.0) };
        let mut out: Vec<(String, bool)> = Vec::new();
        let mut walk_errs = 0usize;
        let mut non_utf8 = 0usize;

        loop {
            let ent = unsafe { libc::readdir(guard.0) };
            if ent.is_null() {
                break;
            }
            let (name_ptr, d_type) = unsafe { ((*ent).d_name.as_ptr(), (*ent).d_type) };
            let cstr = unsafe { CStr::from_ptr(name_ptr) };
            let bytes = cstr.to_bytes();
            if bytes == b"." || bytes == b".." {
                continue;
            }
            let Ok(name_str) = std::str::from_utf8(bytes) else {
                non_utf8 += 1;
                continue;
            };
            let is_dir = if d_type == libc::DT_DIR {
                true
            } else if d_type == libc::DT_UNKNOWN {
                let mut st: libc::stat = unsafe { std::mem::zeroed() };
                if unsafe {
                    libc::fstatat(dir_fd, name_ptr, &mut st, libc::AT_SYMLINK_NOFOLLOW)
                } == 0
                {
                    (st.st_mode & libc::S_IFMT) == libc::S_IFDIR
                } else {
                    walk_errs += 1;
                    continue;
                }
            } else {
                false
            };
            out.push((name_str.to_string(), is_dir));
        }

        Ok((out, walk_errs, non_utf8))
    }
}

#[cfg(not(unix))]
struct OpenedDir {
    meta: (i64, i64),
}

#[cfg(not(unix))]
fn open_dir_with_meta(path: &str) -> Result<OpenedDir, std::io::ErrorKind> {
    let meta = read_dir_mtime_ctime_result(path)?;
    Ok(OpenedDir { meta })
}

#[cfg(not(unix))]
impl OpenedDir {
    fn read_entries(self, dir_path: &str) -> Result<(Vec<(String, bool)>, usize, usize), std::io::ErrorKind> {
        let rd = std::fs::read_dir(dir_path).map_err(|e| e.kind())?;
        let mut out: Vec<(String, bool)> = Vec::new();
        let mut walk_errs = 0usize;
        let mut non_utf8 = 0usize;
        for entry_res in rd {
            let Ok(entry) = entry_res else {
                walk_errs += 1;
                continue;
            };
            let Ok(ft) = entry.file_type() else {
                walk_errs += 1;
                continue;
            };
            let os_name = entry.file_name();
            let Some(name_str) = os_name.to_str() else {
                non_utf8 += 1;
                continue;
            };
            out.push((name_str.to_string(), ft.is_dir()));
        }
        Ok((out, walk_errs, non_utf8))
    }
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
pub(crate) fn normalize_exclude_path(path: &str) -> &str {
    let trimmed = path.trim_end_matches(['/', '\\']);
    if trimmed.is_empty() && path.starts_with('/') {
        "/"
    } else {
        trimmed
    }
}

/// 规范化并去重扫描根目录：移除重复项和已被祖先目录覆盖的子目录，
/// 避免父子 root 同时选中时重复遍历。
///
/// P1-06：若祖先 root 的遍历会被 `excludePaths` / `excludeNames` 剪掉通往子 root 的路径
/// （例如选 `/u` 且排除 `/u/docs`，同时显式回选 `/u/docs/a`），则**必须保留**该显式子 root。
fn dedup_roots(
    roots: &[String],
    exclude_names: &[String],
    exclude_paths: &HashSet<String>,
) -> Vec<String> {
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
        let covered = out
            .iter()
            .any(|parent| root_reachable_from_ancestor(parent, &cand, exclude_names, exclude_paths));
        if !covered {
            out.push(cand);
        }
    }
    out
}

/// 从祖先 root 出发的扫描是否会实际走到 `cand`。逐段检查 `cand` 相对 `parent` 的路径：
/// 任一目录段命中排除名，或任一前缀命中 excludePaths，都会让祖先遍历提前剪掉该分支。
fn root_reachable_from_ancestor(
    parent: &str,
    cand: &str,
    exclude_names: &[String],
    exclude_paths: &HashSet<String>,
) -> bool {
    if !is_same_or_under(cand, parent) {
        return false;
    }
    if cand == parent {
        return true;
    }
    let start = if parent == "/" { 1 } else { parent.len() };
    let rest = &cand[start..];
    let mut offset = start;
    for seg in rest.split(['/', '\\']) {
        if seg.is_empty() {
            offset += 1;
            continue;
        }
        let end = offset + seg.len();
        // 隐藏段（`.` 开头）同样会被祖先遍历跳过；显式回选的子 root 必须保留。
        if seg.starts_with('.') || is_excluded_name(seg, exclude_names) {
            return false;
        }
        if !exclude_paths.is_empty()
            && exclude_paths.contains(normalize_exclude_path(&cand[..end]))
        {
            return false;
        }
        offset = end + 1;
    }
    true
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

/// 配置过滤器用的目录规范化（去掉尾部分隔符，但保留根 `/`）。
#[inline]
fn normalize_policy_dir(path: &str) -> &str {
    let trimmed = path.trim_end_matches(['/', '\\']);
    if trimmed.is_empty() && path.starts_with('/') {
        "/"
    } else {
        trimmed
    }
}

/// 当前扫描/刷新配置的过滤器：由 `engine::EngineConfig` 构造。
///
/// 同时用于 `Overlay::refresh_dir`（单个目录浅刷新）与 `graft_old_subtree`
/// （不可读目录保留旧子树时按当前 roots/excludes 过滤，P2-5）。
#[derive(Clone, Debug, Default)]
pub struct RefreshPolicy {
    roots: Vec<String>,
    exclude_names: Vec<String>,
    exclude_paths: Vec<String>,
}

impl RefreshPolicy {
    pub fn new(roots: &[String], exclude_names: &[String], exclude_paths: &[String]) -> Self {
        Self {
            roots: roots
                .iter()
                .map(|r| normalize_policy_dir(r).to_string())
                .filter(|r| !r.is_empty())
                .collect(),
            exclude_names: exclude_names.to_vec(),
            exclude_paths: exclude_paths
                .iter()
                .map(|p| normalize_exclude_path(p).to_string())
                .filter(|p| !p.is_empty())
                .collect(),
        }
    }

    /// 最具体的匹配根：显式勾选的嵌套 root 优先于其祖先 root（支持“排除父目录后回选子目录”）。
    fn matching_root<'a>(&'a self, clean_dir: &str) -> Option<&'a str> {
        self.roots
            .iter()
            .filter(|root| is_same_or_under(clean_dir, root))
            .max_by_key(|root| root.len())
            .map(String::as_str)
    }

    /// 目录本身是否允许：位于授权根内、根以下路径无隐藏/排除名、且不位于被排除路径。
    pub fn allows_dir(&self, dir_path: &str) -> bool {
        let clean = normalize_policy_dir(dir_path);
        let Some(root) = self.matching_root(clean) else {
            return false;
        };
        if !self.exclude_paths.is_empty() {
            // 逐级检查 root 以下的祖先前缀（root 自身即使等于 exclude 也照常作为显式根）。
            let mut cursor = clean;
            loop {
                if cursor == root {
                    break;
                }
                if is_same_or_under(cursor, root)
                    && self.exclude_paths.iter().any(|ex| ex == cursor)
                {
                    return false;
                }
                let (parent, _) = split_parent_name(cursor);
                if parent == cursor || parent.is_empty() {
                    break;
                }
                cursor = parent;
            }
        }
        let rest = relative_rest(clean, root);
        for seg in rest.split(['/', '\\']) {
            if seg.is_empty() {
                continue;
            }
            if seg.starts_with('.') || is_excluded_name(seg, &self.exclude_names) {
                return false;
            }
        }
        true
    }

    /// 条目的名字级/路径级基础过滤（不看 exclude_names，因为只对目录生效）。
    pub fn allows_entry_basic(&self, parent_dir: &str, name: &str) -> bool {
        if name.is_empty() || name.starts_with('.') {
            return false;
        }
        let clean = normalize_policy_dir(parent_dir);
        let Some(root) = self.matching_root(clean) else {
            return false;
        };
        let full = join_dir_name(clean, name);
        if !is_same_or_under(&full, root) {
            return false;
        }
        if self.exclude_paths.iter().any(|ex| ex == &full) {
            return false;
        }
        true
    }

    /// 完整条目过滤：目录还要应用 exclude_names；文件不受名字排除规则影响（与扫描器一致）。
    pub fn allows_entry(&self, parent_dir: &str, name: &str, is_dir: bool) -> bool {
        self.allows_entry_basic(parent_dir, name)
            && (!is_dir || !is_excluded_name(name, &self.exclude_names))
    }
}

/// 去掉 root 前缀后的相对路径片段（不含 root 自身）。
fn relative_rest<'a>(path: &'a str, root: &str) -> &'a str {
    if root == "/" {
        return path.strip_prefix('/').unwrap_or(path);
    }
    let rest = path.strip_prefix(root).unwrap_or("");
    rest.trim_start_matches(['/', '\\'])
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
        assert_eq!(s1.metas.load(idx1).0, 3);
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
        assert_eq!(s2.metas.load(idx1_after).0, 10, "原地改写后的 size 必须更新");
        assert!(s2.metas.is_verified(idx1_after, g2));
        assert!(s2.find_by_path(&f2.to_string_lossy()).is_none(), "删除的文件必须消失");
        let idx3 = s2.find_by_path(&f3.to_string_lossy()).unwrap();
        assert_eq!(s2.metas.load(idx3).0, 4, "新增文件必须被校准");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn dedup_roots_collapses_duplicates_and_nested_children() {
        let out = dedup_roots(
            &[
                "/a/b/c".to_string(),
                "/a/b/".to_string(),
                "/a/b".to_string(),
                "/a/bc".to_string(),
                "/x".to_string(),
            ],
            &[],
            &HashSet::new(),
        );
        assert_eq!(out, vec!["/x", "/a/b", "/a/bc"]);

        // P1-06：祖先 root 的排除路径会剪掉通往子 root 的分支 → 必须保留显式子 root。
        let excluded: HashSet<String> = ["/a/b/c".to_string()].into_iter().collect();
        let out = dedup_roots(
            &["/a".to_string(), "/a/b/c".to_string(), "/a/b/d".to_string()],
            &[],
            &excluded,
        );
        assert!(out.contains(&"/a".to_string()));
        assert!(out.contains(&"/a/b/c".to_string()), "explicit hole root must survive");
        assert!(!out.contains(&"/a/b/d".to_string()), "reachable nested root still collapses");

        // 排除名同理：祖先遍历会跳过名为 `docs` 的段。
        let out = dedup_roots(
            &["/u".to_string(), "/u/docs/a".to_string()],
            &["docs".to_string()],
            &HashSet::new(),
        );
        assert_eq!(out, vec!["/u", "/u/docs/a"]);
    }

    /// P1-06：排除父目录后显式回选更深子目录，必须真正扫进该子目录，而兄弟目录仍被排除。
    #[test]
    fn nested_root_under_excluded_path_or_name_is_scanned() {
        let root = scratch("hole_include");
        let docs = root.join("docs");
        let a = docs.join("a");
        let b = docs.join("b");
        std::fs::create_dir_all(&a).unwrap();
        std::fs::create_dir_all(&b).unwrap();
        let top = root.join("top.txt");
        let keep = a.join("keep.txt");
        let skip = b.join("skip.txt");
        std::fs::write(&top, b"t").unwrap();
        std::fs::write(&keep, b"k").unwrap();
        std::fs::write(&skip, b"s").unwrap();

        let root_str = root.to_string_lossy().into_owned();
        let a_str = a.to_string_lossy().into_owned();
        let docs_str = docs.to_string_lossy().into_owned();

        // 1) excludePaths 挖洞
        let index = Arc::new(FileIndex::new());
        let g1 = index.begin_generation();
        ScanJob::new(
            vec![root_str.clone(), a_str.clone()],
            vec![],
            vec![docs_str.clone()],
            Arc::clone(&index),
            g1,
        )
        .with_mode(ScanMode::Full)
        .run();
        let s1 = index.current_store();
        assert!(s1.find_by_path(&top.to_string_lossy()).is_some());
        assert!(s1.find_by_path(&keep.to_string_lossy()).is_some(), "explicit nested root must be scanned");
        assert!(s1.find_by_path(&skip.to_string_lossy()).is_none(), "excluded sibling must stay excluded");
        assert!(s1.find_by_path(&docs_str).is_none(), "excluded dir itself must not be indexed");

        // 2) excludeNames 挖洞
        let index2 = Arc::new(FileIndex::new());
        let g2 = index2.begin_generation();
        ScanJob::new(
            vec![root_str, a_str],
            vec!["docs".to_string()],
            vec![],
            Arc::clone(&index2),
            g2,
        )
        .with_mode(ScanMode::Full)
        .run();
        let s2 = index2.current_store();
        assert!(s2.find_by_path(&keep.to_string_lossy()).is_some(), "explicit nested root must survive excluded-name ancestor");
        assert!(s2.find_by_path(&skip.to_string_lossy()).is_none());

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn dir_meta_for_snapshot_marks_racy_dirs_non_prunable() {
        let started = 1_800_000_000i64;
        // 远早于扫描起点：可信真实时间戳，可参与下次剪枝。
        assert_eq!(
            dir_meta_for_snapshot(started - 100, started - 90, started),
            (started - 100, started - 90)
        );
        // mtime 或 ctime 落在 [started - 2, ..]：写哨兵，下次增量绝不剪枝。
        assert_eq!(
            dir_meta_for_snapshot(started - 2, started - 100, started),
            DIR_META_SENTINEL
        );
        assert_eq!(
            dir_meta_for_snapshot(started - 100, started - 1, started),
            DIR_META_SENTINEL
        );
        // 扫描期间被修改（晚于扫描起点）：哨兵。
        assert_eq!(
            dir_meta_for_snapshot(started + 5, started + 5, started),
            DIR_META_SENTINEL
        );
        // 有效真实目录时间戳永远不等于哨兵，`same_ts` 不会误命中。
        assert_ne!(DIR_META_SENTINEL, (started, started));
    }

    /// P1-01 确定性复现：全量扫描 readdir 之后、阶段 2 采样之前目录发生变更。
    /// 旧实现会把采样到的（更新后的）时间戳写入快照，下次增量在 saved_at 足够晚、
    /// 热窗已过时就会剪枝该目录并永久漏掉迟到文件。修复后必须写入哨兵并拒绝剪枝。
    #[test]
    fn full_scan_racy_dir_gets_sentinel_and_next_incremental_finds_late_change() {
        let root = scratch("racy_full");
        let sub = root.join("sub");
        std::fs::create_dir_all(&sub).unwrap();
        let early = sub.join("early.txt");
        std::fs::write(&early, b"early").unwrap();
        let root_str = root.to_string_lossy().into_owned();
        let sub_str = sub.to_string_lossy().into_owned();
        let now_sec = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64;

        let index = Arc::new(FileIndex::new());
        let g1 = index.begin_generation();
        let job1 = ScanJob::new(vec![root_str.clone()], vec![], vec![], Arc::clone(&index), g1)
            .with_mode(ScanMode::Full);
        let ns1 = job1.scan_namespace().unwrap();
        assert_eq!(ns1.walked_roots, 1);

        // 变更发生在 readdir 完成之后、阶段 2 采样目录时间戳之前。
        let late = sub.join("late.txt");
        std::fs::write(&late, b"late").unwrap();

        let meta1 = job1.scan_meta().unwrap();
        assert!(meta1.verified >= 1);
        let s1 = index.current_store();
        assert!(s1.find_by_path(&late.to_string_lossy()).is_none());
        let sub_did = s1.dir_id_of(&sub_str).unwrap();
        assert_eq!(
            s1.dir_meta(sub_did),
            DIR_META_SENTINEL,
            "racy dir must carry non-prunable sentinel in the snapshot"
        );

        // 模拟快照落盘在很晚之后（若存了真实时间戳，safe_racy/hot 都会允许剪枝）。
        let snap_dir = scratch("racy_full_snap");
        let snap_file = snap_dir.join(crate::snapshot::SNAPSHOT_FILE);
        let cfg_hash = crate::snapshot::config_hash(std::slice::from_ref(&root_str), &[], &[]);
        let far_saved_sec = now_sec + HOT_DIR_WINDOW_SECS + 100_000;
        crate::snapshot::save(&snap_file, &s1, cfg_hash, far_saved_sec * 1000).unwrap();
        let loaded = crate::snapshot::load_filtered(&snap_file, cfg_hash, |_| true).unwrap();
        assert_eq!(
            loaded.store.dir_meta(loaded.store.dir_id_of(&sub_str).unwrap()),
            DIR_META_SENTINEL,
            "sentinel must survive snapshot round-trip"
        );

        let index2 = Arc::new(FileIndex::new());
        assert!(index2.restore(loaded.store));
        let future_now = now_sec + HOT_DIR_WINDOW_SECS + 200_000;
        let g2 = index2.begin_generation();
        ScanJob::new(vec![root_str], vec![], vec![], Arc::clone(&index2), g2)
            .with_mode(ScanMode::Incremental)
            .with_now_override(future_now)
            .run();
        let s2 = index2.current_store();
        assert!(
            s2.find_by_path(&late.to_string_lossy()).is_some(),
            "incremental scan must not prune the racy directory; late file must be discovered"
        );

        let _ = std::fs::remove_dir_all(&root);
        let _ = std::fs::remove_dir_all(&snap_dir);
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
        // 用未来时间作为扫描起点，让刚创建的目录时间戳相对扫描起点“足够旧”，
        // 以便验证真实时间戳被写入且可参与后续剪枝（P1-01）。
        let now_sec = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64;
        let aged_now = now_sec + HOT_DIR_WINDOW_SECS + 10_000;
        let index = Arc::new(FileIndex::new());
        let g1 = index.begin_generation();
        ScanJob::new(vec![root_str.clone()], vec![], vec![], Arc::clone(&index), g1)
            .with_mode(ScanMode::Full)
            .with_now_override(aged_now)
            .run();

        // 构造一个模拟的「10 天前落盘」的 V3 快照（把目录 mtime/ctime 设为比当前晚于 0 且早于 7 天前的真实值不改磁盘，
        // 而是把 `saved_at_sec` 和目录记录对齐，或者直接测试快照恢复 + 增量扫描）：
        // 注意：真实文件系统目录 mtime 是当前时间，所以 `now_sec - cur_mtime < 7d` 会落入热目录保护窗；
        // 我们验证：(a) 刚创建的目录受 7 天热目录保护窗保护，不被剪枝；
        // (b) 当目录 mtime 足够老（通过 snapshot saved_at_sec 与 can_prune 边界）时，能正确剪枝。
        let (old_mtime, old_ctime) = read_dir_mtime_ctime(&old_dir_str).unwrap();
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
        assert_eq!(s3.metas.load(keep_idx).0, 10);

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
        // 用未来扫描起点让当前目录时间戳被视为“已足够旧”，从而写入真实时间戳而非哨兵。
        let real_now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64;
        let future_now = real_now + HOT_DIR_WINDOW_SECS + 10_000;
        let index = Arc::new(FileIndex::new());
        let g1 = index.begin_generation();
        ScanJob::new(vec![root_str.clone()], vec![], vec![], Arc::clone(&index), g1)
            .with_mode(ScanMode::Full)
            .with_now_override(future_now)
            .run();
        let s1 = index.current_store();
        let p_did = s1.dir_id_of(&parent_only_str).unwrap();
        assert_ne!(s1.dir_meta(p_did), (0, 0), "纯目录父节点必须采集 dir_meta");
        assert_ne!(
            s1.dir_meta(p_did),
            DIR_META_SENTINEL,
            "aged dirs must store real timestamps so they can be pruned later"
        );
        let (sub_mtime, _) = s1.dir_meta(s1.dir_id_of(&sub_str).unwrap());
        assert!((sub_mtime - real_now).abs() <= 5, "real dir mtime must be preserved");

        let snap_dir = scratch("inc_deep_snap");
        let snap_file = snap_dir.join(crate::snapshot::SNAPSHOT_FILE);
        let cfg_hash = crate::snapshot::config_hash(std::slice::from_ref(&root_str), &[], &[]);

        // 2. 模拟 10 天后增量启动（避开 racy-git 与 7 天热窗）：
        //    - 冷目录 (`root`, `parent_only`, `sub`) 被真实剪枝 (`pruned_dirs >= 3`)
        //    - 热目录 (`Desktop`) 仍实时 stat，但因 size/mtime 未变，meta.changed == 0 且 persist_version 不递增
        //    - on_ns_done 被调用（确保 Overlay 裁剪），on_cal_done 不被调用（0 字节写盘）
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
        let meta2 = job2.scan_meta().unwrap();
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

    /// P2-11：把失败目录的旧子树完整移植回新 builder，保留原 `(size, mtime)`。
    #[test]
    fn graft_old_subtree_preserves_exact_entry_and_descendants() {
        let mut prev = IndexBuilder::with_capacity(8);
        prev.push_path("/root/sub", KIND_FOLDER, 0, 10);
        prev.push_path("/root/sub/a.txt", crate::file_kind::KIND_DOCUMENT, 5, 20);
        prev.push_path("/root/sub/deep", KIND_FOLDER, 0, 30);
        prev.push_path("/root/sub/deep/b.pdf", crate::file_kind::KIND_DOCUMENT, 7, 40);
        let prev_store = prev.finish();

        let mut builder = IndexBuilder::with_capacity(8);
        let policy = RefreshPolicy::new(&["/root".to_string()], &[], &[]);
        let grafted =
            graft_old_subtree(&prev_store, &mut builder, "/root/sub", &policy, &[]);
        let rebuilt = builder.finish();
        assert_eq!(grafted, 4, "folder entry + a.txt + deep + b.pdf");
        assert_eq!(rebuilt.len(), 4);
        for (path, size) in [
            ("/root/sub", 0),
            ("/root/sub/a.txt", 5),
            ("/root/sub/deep", 0),
            ("/root/sub/deep/b.pdf", 7),
        ] {
            let idx = rebuilt.find_by_path(path).unwrap_or_else(|| panic!("missing {path}"));
            assert_eq!(rebuilt.metas.load(idx).0, size);
        }
    }

    /// P2-11 / P2-13：全部 root 不可读或不存在时保留旧的好索引，上报 error/failedCount。
    #[test]
    fn all_roots_failed_keeps_old_store_and_reports_error() {
        let dir = scratch("all_failed");
        let keep = dir.join("keep.txt");
        std::fs::write(&keep, b"keep").unwrap();
        let dir_str = dir.to_string_lossy().into_owned();

        let index = Arc::new(FileIndex::new());
        let g1 = index.begin_generation();
        ScanJob::new(vec![dir_str.clone()], vec![], vec![], Arc::clone(&index), g1)
            .with_mode(ScanMode::Full)
            .run();
        // 根自身 folder 条目 + keep.txt
        assert_eq!(index.len(), 2);
        assert_eq!(index.snapshot().failed_count, 0);
        assert_eq!(index.error_text(), "");

        let missing = dir.join("does_not_exist");
        let g2 = index.begin_generation();
        ScanJob::new(
            vec![missing.to_string_lossy().into_owned()],
            vec![],
            vec![],
            Arc::clone(&index),
            g2,
        )
        .with_mode(ScanMode::Full)
        .run();

        // 旧的好 store 必须原样保留，不能提交空索引。
        let after = index.current_store();
        assert_eq!(after.len(), 2);
        assert!(after.find_by_path(&keep.to_string_lossy()).is_some());
        let snap = index.snapshot();
        assert!(!snap.scanning, "scanning must not stay stuck");
        assert!(!snap.calibrating);
        assert!(snap.failed_count >= 1);
        assert!(
            index.error_text().starts_with("all roots failed: "),
            "unexpected error: {}",
            index.error_text()
        );

        // 再次成功扫描必须清空 error/failedCount。
        let g3 = index.begin_generation();
        ScanJob::new(vec![dir_str], vec![], vec![], Arc::clone(&index), g3)
            .with_mode(ScanMode::Full)
            .run();
        let snap3 = index.snapshot();
        assert_eq!(snap3.failed_count, 0);
        assert_eq!(index.error_text(), "");

        let _ = std::fs::remove_dir_all(&dir);
    }

    /// P2-13：阶段 1 与阶段 2 之间文件消失导致 stat 失败 → partial scan 状态；
    /// 成功扫描后 error/failedCount 清空。
    #[test]
    fn stat_failure_marks_partial_and_success_clears_it() {
        let dir = scratch("stat_fail");
        let ephemeral = dir.join("ephemeral.txt");
        let keep = dir.join("keep.txt");
        std::fs::write(&ephemeral, b"gone").unwrap();
        std::fs::write(&keep, b"keep").unwrap();
        let dir_str = dir.to_string_lossy().into_owned();
        let ephemeral_path = ephemeral.to_string_lossy().into_owned();
        let remove_target = ephemeral.clone();

        let index = Arc::new(FileIndex::new());
        let g1 = index.begin_generation();
        ScanJob::new(vec![dir_str.clone()], vec![], vec![], Arc::clone(&index), g1)
            .with_mode(ScanMode::Full)
            .with_between_hook(move || {
                let _ = std::fs::remove_file(&remove_target);
            })
            .run();

        let snap = index.snapshot();
        assert!(!snap.scanning);
        assert!(!snap.calibrating);
        assert_eq!(snap.failed_count, 1);
        assert!(
            index.error_text().starts_with("partial scan: "),
            "unexpected error: {}",
            index.error_text()
        );
        // 失败条目保留旧值（不是直接清空），供 UI 显示占位符。
        let s = index.current_store();
        assert!(s.find_by_path(&ephemeral_path).is_some());
        assert!(s.find_by_path(&keep.to_string_lossy()).is_some());

        let g2 = index.begin_generation();
        ScanJob::new(vec![dir_str], vec![], vec![], Arc::clone(&index), g2)
            .with_mode(ScanMode::Full)
            .run();
        let snap2 = index.snapshot();
        assert_eq!(snap2.failed_count, 0);
        assert_eq!(index.error_text(), "");
        // 根自身 folder 条目 + keep.txt
        assert_eq!(snap2.count, 2);

        let _ = std::fs::remove_dir_all(&dir);
    }

    /// P2-11：不可读子目录不能清空旧子树，且扫描必须标记 partial（Unix 权限路径）。
    #[cfg(unix)]
    #[test]
    fn unreadable_subtree_is_preserved_and_scan_marked_partial() {
        use std::os::unix::fs::PermissionsExt;

        let root = scratch("unreadable");
        let blocked = root.join("blocked");
        let deep = blocked.join("deep");
        std::fs::create_dir_all(&deep).unwrap();
        let ok = root.join("ok.txt");
        let old = deep.join("old.txt");
        std::fs::write(&ok, b"ok").unwrap();
        std::fs::write(&old, b"old").unwrap();
        let root_str = root.to_string_lossy().into_owned();
        let old_str = old.to_string_lossy().into_owned();

        let index = Arc::new(FileIndex::new());
        let g1 = index.begin_generation();
        ScanJob::new(vec![root_str.clone()], vec![], vec![], Arc::clone(&index), g1)
            .with_mode(ScanMode::Full)
            .run();
        assert!(index.current_store().find_by_path(&old_str).is_some());

        std::fs::set_permissions(&blocked, std::fs::Permissions::from_mode(0o000)).unwrap();
        if std::fs::read_dir(&blocked).is_ok() {
            // 以 root 运行时可读；跳过断言并恢复权限。
            std::fs::set_permissions(&blocked, std::fs::Permissions::from_mode(0o755)).unwrap();
            let _ = std::fs::remove_dir_all(&root);
            return;
        }
        let g2 = index.begin_generation();
        ScanJob::new(vec![root_str], vec![], vec![], Arc::clone(&index), g2)
            .with_mode(ScanMode::Full)
            .run();
        std::fs::set_permissions(&blocked, std::fs::Permissions::from_mode(0o755)).unwrap();

        let s = index.current_store();
        assert!(
            s.find_by_path(&old_str).is_some(),
            "unreadable subtree must keep old entries"
        );
        assert!(s.find_by_path(&ok.to_string_lossy()).is_some());
        let snap = index.snapshot();
        assert!(snap.failed_count >= 1);
        assert!(index.error_text().starts_with("partial scan: "));

        let _ = std::fs::remove_dir_all(&root);
    }

    /// P2-5：graft 旧子树必须服从当前 exclude 策略，且跳过本轮已成功走过的嵌套 root。
    #[test]
    fn graft_respects_walked_nested_roots_and_current_exclude_policy() {
        use crate::file_kind::KIND_DOCUMENT;

        let mut prev = IndexBuilder::with_capacity(16);
        prev.push_path("/u", KIND_FOLDER, 0, 10);
        prev.push_path("/u/top.txt", KIND_DOCUMENT, 1, 10);
        prev.push_path("/u/.hidden", KIND_FOLDER, 0, 10);
        prev.push_path("/u/.hidden/secret.txt", KIND_DOCUMENT, 1, 10);
        prev.push_path("/u/excluded_dir", KIND_FOLDER, 0, 10);
        prev.push_path("/u/excluded_dir/old.txt", KIND_DOCUMENT, 1, 10);
        prev.push_path("/u/docs", KIND_FOLDER, 0, 10);
        prev.push_path("/u/docs/a", KIND_FOLDER, 0, 10);
        prev.push_path("/u/docs/a/fresh.txt", KIND_DOCUMENT, 1, 10);
        prev.push_path("/u/docs/a/stale_deleted.txt", KIND_DOCUMENT, 1, 10);
        prev.push_path("/u/docs/b", KIND_FOLDER, 0, 10);
        prev.push_path("/u/docs/b/old_b.txt", KIND_DOCUMENT, 1, 10);
        let prev_store = prev.finish();

        // 1) 排除 `/u/docs`（但显式回选 `/u/docs/a` 且该 root 本轮成功走过）。
        let policy = RefreshPolicy::new(
            &["/u".to_string(), "/u/docs/a".to_string()],
            &["excluded_dir".to_string()],
            &["/u/docs".to_string()],
        );
        let mut builder = IndexBuilder::with_capacity(16);
        let grafted = graft_old_subtree(
            &prev_store,
            &mut builder,
            "/u",
            &policy,
            &["/u/docs/a".to_string()],
        );
        let rebuilt = builder.finish();
        assert_eq!(grafted, 2, "only /u exact entry + /u/top.txt should be grafted");
        assert!(rebuilt.find_by_path("/u").is_some());
        assert!(rebuilt.find_by_path("/u/top.txt").is_some());
        assert!(rebuilt.find_by_path("/u/.hidden/secret.txt").is_none());
        assert!(rebuilt.find_by_path("/u/excluded_dir/old.txt").is_none());
        assert!(rebuilt.find_by_path("/u/docs/b/old_b.txt").is_none());
        assert!(
            rebuilt.find_by_path("/u/docs/a/fresh.txt").is_none(),
            "walked nested root entries must not be re-grafted"
        );
        assert!(rebuilt.find_by_path("/u/docs/a/stale_deleted.txt").is_none());

        // 2) 未排除 /u/docs：保留未走过分支的旧数据，但成功走过的 /u/docs/a 下旧/已删除条目不得回流。
        let policy2 = RefreshPolicy::new(&["/u".to_string(), "/u/docs/a".to_string()], &[], &[]);
        let mut builder2 = IndexBuilder::with_capacity(16);
        let grafted2 = graft_old_subtree(
            &prev_store,
            &mut builder2,
            "/u",
            &policy2,
            &["/u/docs/a".to_string()],
        );
        let rebuilt2 = builder2.finish();
        // /u, /u/top.txt, /u/excluded_dir, /u/excluded_dir/old.txt, /u/docs, /u/docs/b, /u/docs/b/old_b.txt
        assert_eq!(grafted2, 7, "hidden entries skipped; walked nested root skipped");
        assert!(rebuilt2.find_by_path("/u/top.txt").is_some());
        assert!(rebuilt2.find_by_path("/u/docs/b/old_b.txt").is_some());
        assert!(rebuilt2.find_by_path("/u/excluded_dir/old.txt").is_some());
        assert!(rebuilt2.find_by_path("/u/.hidden/secret.txt").is_none());
        assert!(rebuilt2.find_by_path("/u/docs/a/fresh.txt").is_none());
        assert!(rebuilt2.find_by_path("/u/docs/a/stale_deleted.txt").is_none());
    }

    /// P3：regular-file root 只应计 1 次失败（不得因 roots_total - walked_roots 再计一次）。
    #[test]
    fn regular_file_root_counts_as_single_failure() {
        let dir = scratch("root_file_count");
        let file = dir.join("not_a_dir.txt");
        std::fs::write(&file, b"x").unwrap();
        let file_str = file.to_string_lossy().into_owned();

        let index = Arc::new(FileIndex::new());
        let g = index.begin_generation();
        ScanJob::new(vec![file_str], vec![], vec![], Arc::clone(&index), g)
            .with_mode(ScanMode::Full)
            .run();
        let snap = index.snapshot();
        assert_eq!(snap.failed_count, 1, "regular-file root must not be double counted");
        assert!(
            index.error_text().starts_with("all roots failed: 0/1"),
            "error={}",
            index.error_text()
        );

        // 硬失败根（regular file）+ 缺失根：恰好 2 次失败（硬失败根不能再按 missing 重复计）。
        let missing = dir.join("missing_root");
        let g2 = index.begin_generation();
        ScanJob::new(
            vec![
                file.to_string_lossy().into_owned(),
                missing.to_string_lossy().into_owned(),
            ],
            vec![],
            vec![],
            Arc::clone(&index),
            g2,
        )
        .with_mode(ScanMode::Full)
        .run();
        assert_eq!(
            index.snapshot().failed_count,
            2,
            "one regular-file root + one missing root => 2 failures"
        );
        assert!(index.error_text().starts_with("all roots failed: 0/2"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// P3：静默增量把 sentinel 目录 meta 写回真实值时必须推进 persist_version，
    /// 否则完成回调不会补写快照，磁盘永远保留旧哨兵、下次无法剪枝。
    #[test]
    fn quiet_incremental_sentinel_dir_meta_bumps_persist_version() {
        use crate::file_kind::KIND_DOCUMENT;

        let root = scratch("quiet_sentinel");
        let sub = root.join("sub");
        std::fs::create_dir_all(&sub).unwrap();
        let early = sub.join("early.txt");
        std::fs::write(&early, b"early").unwrap();
        let root_str = root.to_string_lossy().into_owned();
        let sub_str = sub.to_string_lossy().into_owned();
        let early_str = early.to_string_lossy().into_owned();
        let now_sec = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64;

        let mut b = IndexBuilder::with_capacity(4);
        b.push_path(&root_str, KIND_FOLDER, 0, 0);
        b.push_path(&sub_str, KIND_FOLDER, 0, 0);
        b.push_path(&early_str, KIND_DOCUMENT, 5, 10);
        for dir in [&root_str, &sub_str] {
            let did = b.intern_dir(dir);
            b.set_dir_meta(did, DIR_META_SENTINEL.0, DIR_META_SENTINEL.1);
        }
        // 让包含 root 的父目录也带 sentinel：避免 scan_meta 因 `/`（或盘符父目录）的 (0,0)
        // 顺带设置 dir_meta_dirty，从而确保 persist 推进只来自 sentinel -> real 的增量写回。
        let (root_parent, _) = split_parent_name(&root_str);
        let parent_did = b.intern_dir(root_parent);
        b.set_dir_meta(parent_did, DIR_META_SENTINEL.0, DIR_META_SENTINEL.1);
        let s1 = b.finish();
        let cfg_hash = crate::snapshot::config_hash(std::slice::from_ref(&root_str), &[], &[]);
        let snap_dir = scratch("quiet_sentinel_snap");
        let snap_file = snap_dir.join(crate::snapshot::SNAPSHOT_FILE);
        let far_saved_sec = now_sec + HOT_DIR_WINDOW_SECS + 100_000;
        crate::snapshot::save(&snap_file, &s1, cfg_hash, far_saved_sec * 1000).unwrap();
        let loaded = crate::snapshot::load_filtered(&snap_file, cfg_hash, |_| true).unwrap();

        let index2 = Arc::new(FileIndex::new());
        assert!(index2.restore(loaded.store));
        let future_now = now_sec + HOT_DIR_WINDOW_SECS + 200_000;
        let g2 = index2.begin_generation();
        let cal_done = Arc::new(AtomicUsize::new(0));
        let cal_flag = Arc::clone(&cal_done);
        ScanJob::new(vec![root_str], vec![], vec![], Arc::clone(&index2), g2)
            .with_mode(ScanMode::Incremental)
            .with_now_override(future_now)
            .with_callbacks(
                Box::new(|| {}),
                Box::new(move || {
                    cal_flag.fetch_add(1, Ordering::SeqCst);
                }),
            )
            .run();

        let s2 = index2.current_store();
        let sub_did = s2.dir_id_of(&sub_str).unwrap();
        assert_ne!(
            s2.dir_meta(sub_did),
            DIR_META_SENTINEL,
            "quiet incremental should rewrite sentinel dir meta to real value"
        );
        assert!(
            index2.persist_version() > 0,
            "sentinel->real dir meta change must bump persist_version so the snapshot gets rewritten"
        );
        assert_eq!(
            cal_done.load(Ordering::SeqCst),
            1,
            "completion callback must fire so the quiet incremental rewrites dir metas to disk"
        );

        let _ = std::fs::remove_dir_all(&root);
        let _ = std::fs::remove_dir_all(&snap_dir);
    }
}
