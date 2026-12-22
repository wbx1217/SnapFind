use crate::hydrate::Hydrated;
use crate::index::{FileIndex, IndexSnapshot};
use crate::model::IndexStore;
use crate::overlay::Overlay;
use crate::query::{QueryResult, SearchOptions, SortSpec};
use crate::query_parser::SearchMode;
use crate::scanner::{ScanJob, ScanMode};
use crate::snapshot;
use crate::treemap::{self, Metric, TreemapCache, TreemapResult};
use parking_lot::{Mutex, RwLock};
use rustc_hash::FxHashMap;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Weak};

/// 快照落盘的最小间隔（非 force 时节流）。
const SNAPSHOT_MIN_INTERVAL_MS: u64 = 10_000;

/// 统一的引擎配置：单把 `RwLock` 原子读写，避免 `roots` / `exclude_*` / `cache_dir` 撕裂读。
#[derive(Clone, Default)]
struct EngineConfig {
    roots: Vec<String>,
    exclude_names: Vec<String>,
    exclude_paths: Vec<String>,
    cache_dir: String,
}

struct NarrowCacheEntry {
    index: Weak<IndexStore>,
    query: String,
    type_mask: u32,
    exts: Vec<String>,
    ids: Arc<Vec<u32>>,
}

fn can_narrow_query(q: &str) -> bool {
    let t = q.trim();
    !t.is_empty() && !t.contains([':', '：', '*', '\'', '/', '\\', '"'])
}

fn can_store_narrow(q: &str) -> bool {
    can_narrow_query(q)
        && q.split_whitespace()
            .all(|w| !w.is_ascii() || w.len() >= 3)
}

fn refines_query(prev: &str, next: &str) -> bool {
    let p = prev.trim();
    !p.is_empty() && next.trim_start().starts_with(p)
}

/// 退后台/托盘闲置、离开空间分布或扫描落盘完成时，主动通知 C 分配器把空闲堆页还给内核。
/// 通过 `dlsym` 运行期探测（零链接依赖）：
/// - OpenHarmony musl/jemalloc 支持 `mallopt(M_PURGE = -101, 0)`；
/// - glibc Linux 支持 `malloc_trim(0)`。
fn purge_allocator_pages() {
    #[cfg(target_os = "linux")]
    {
        use std::sync::OnceLock;
        type MalloptFn = unsafe extern "C" fn(libc::c_int, libc::c_int) -> libc::c_int;
        type MallocTrimFn = unsafe extern "C" fn(libc::size_t) -> libc::c_int;

        static MALLOPT: OnceLock<Option<MalloptFn>> = OnceLock::new();
        static MALLOC_TRIM: OnceLock<Option<MallocTrimFn>> = OnceLock::new();

        let mallopt_fn = *MALLOPT.get_or_init(|| {
            let sym = unsafe { libc::dlsym(libc::RTLD_DEFAULT, c"mallopt".as_ptr()) };
            if sym.is_null() {
                None
            } else {
                Some(unsafe { std::mem::transmute::<*mut libc::c_void, MalloptFn>(sym) })
            }
        });
        if let Some(f) = mallopt_fn {
            // OpenHarmony NDK `<malloc.h>` 官方公开常量：`M_FLUSH_THREAD_CACHE = -1002`；
            // 同步兼容旧版内部 `M_PURGE = -101`（不支持时安全返回 0）。
            const OHOS_M_FLUSH_THREAD_CACHE: libc::c_int = -1002;
            const OHOS_M_PURGE: libc::c_int = -101;
            unsafe {
                let _ = f(OHOS_M_FLUSH_THREAD_CACHE, 0);
                let _ = f(OHOS_M_PURGE, 0);
            }
        }

        let trim_fn = *MALLOC_TRIM.get_or_init(|| {
            let sym = unsafe { libc::dlsym(libc::RTLD_DEFAULT, c"malloc_trim".as_ptr()) };
            if sym.is_null() {
                None
            } else {
                Some(unsafe { std::mem::transmute::<*mut libc::c_void, MallocTrimFn>(sym) })
            }
        });
        if let Some(f) = trim_fn {
            unsafe {
                let _ = f(0);
            }
        }
    }
}

/// 零拷贝目录探针：单轮小变动最多刷新目录数，超出则回落全量增量重建。
const SMALL_DIFF_DIR_LIMIT: usize = 32;
/// Overlay 累积上限：超过后触发全量增量重建压实，防止运行期 Overlay 无限增长。
const OVERLAY_COMPACT_LIMIT: usize = 512;

/// RAII 活跃只读读者守卫：搜索或空间分布建树期间保持 `active_readers > 0`，
/// 让前台空闲轻回收 `trim_mmap_pages()` 自动避让并发读者，杜绝跨核 TLB 抖动。
struct ActiveReaderGuard<'a> {
    counter: &'a AtomicUsize,
}

impl<'a> ActiveReaderGuard<'a> {
    #[inline]
    fn enter(counter: &'a AtomicUsize) -> Self {
        counter.fetch_add(1, Ordering::AcqRel);
        Self { counter }
    }
}

impl Drop for ActiveReaderGuard<'_> {
    #[inline]
    fn drop(&mut self) {
        self.counter.fetch_sub(1, Ordering::AcqRel);
    }
}

/// 搜索引擎门面：持有扫描根目录、索引与扫描配置，编排扫描 / 查询 / 水合 / 落盘。
pub struct SearchEngine {
    index: Arc<FileIndex>,
    config: RwLock<EngineConfig>,
    /// 串行化快照磁盘写，防止阶段一落盘在阶段二之后 rename 反写覆盖。
    snapshot_io_lock: Mutex<()>,
    /// 单调递增的快照请求序号：后发先至时旧任务自动跳过。
    snapshot_seq: AtomicU64,
    last_save_ms: AtomicU64,
    /// 最近一次已成功落盘（或从匹配快照恢复）的 `FileIndex::persist_version()` 与 `config_hash`。
    /// 用于在 PC 端频繁切换窗口（`onBackground -> flushSnapshot`）时 O(1) 跳过无变化的重复写盘。
    saved_persist_version: AtomicU64,
    saved_config_hash: AtomicU64,
    /// Treemap 聚合树缓存。只在换代 / 校准进度跨桶 / 根目录变化时重建；
    /// Resize、下钻、切 metric / max_depth 全部命中缓存。
    treemap_cache: Mutex<Option<TreemapCache>>,
    /// 串行化「更新配置 + 启动扫描」，保证并发的 update_scan_roots 按调用顺序换代（P2-12）。
    scan_start_lock: Mutex<()>,
    /// 当前已恢复快照所对应的配置指纹（0 = 当前 store 不可作为剪枝基线）。
    /// 仅在 restore 且 config_matches 时写入，命名空间提交后清零；
    /// 每次启动扫描用它与本次配置 hash 比较决定 Full/Incremental，绝不复用旧配置的剪枝基线。
    prune_baseline_hash: AtomicU64,
    overlay: RwLock<Overlay>,
    /// 每窗口/请求源独立的取消水位：0 = 主窗，1 = 快搜（P2-02）。
    /// 主窗与快搜各自推进自己的水位，不再互相取消在途请求。
    search_lanes: [AtomicU64; SEARCH_LANE_COUNT],
    narrow_cache: Mutex<Option<NarrowCacheEntry>>,
    /// 活跃只读读者计数（搜索 / 空间分布建树期间 > 0），用于前台轻回收 `trim_mmap_pages()` 避让并发读者防 TLB 抖动。
    active_readers: AtomicUsize,
    /// 轻量目录探针覆盖的目录时间戳（仅记录经 Overlay 局部刷新的目录，全量重建裁剪 Overlay 时同步清空）。
    probe_dir_metas: Mutex<FxHashMap<String, (i64, i64)>>,
    /// 测试钩子：在 refresh_dir 持有 config 读锁、完成策略校验之后、写入 Overlay 之前调用。
    #[cfg(test)]
    refresh_policy_hook: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
}

/// 搜索取消泳道数量（0 = 主窗，1 = 全局快搜）。越界值统一归入 0。
pub const SEARCH_LANE_COUNT: usize = 2;

pub fn normalize_search_lane(lane: u32) -> usize {
    if lane == 1 { 1 } else { 0 }
}

impl SearchEngine {
    pub fn new() -> Self {
        Self {
            index: Arc::new(FileIndex::new()),
            config: RwLock::new(EngineConfig::default()),
            snapshot_io_lock: Mutex::new(()),
            snapshot_seq: AtomicU64::new(0),
            last_save_ms: AtomicU64::new(0),
            saved_persist_version: AtomicU64::new(0),
            saved_config_hash: AtomicU64::new(0),
            treemap_cache: Mutex::new(None),
            scan_start_lock: Mutex::new(()),
            prune_baseline_hash: AtomicU64::new(0),
            overlay: RwLock::new(Overlay::new()),
            search_lanes: [AtomicU64::new(0), AtomicU64::new(0)],
            narrow_cache: Mutex::new(None),
            active_readers: AtomicUsize::new(0),
            probe_dir_metas: Mutex::new(FxHashMap::default()),
            #[cfg(test)]
            refresh_policy_hook: Mutex::new(None),
        }
    }

    pub fn status(&self) -> (IndexSnapshot, Vec<String>, String) {
        let roots = self.config.read().roots.clone();
        (self.index.snapshot(), roots, self.index.error_text())
    }

    /// 原子更新配置并立即启动扫描，消除 `set_scan_config` 与 `start_scan` 之间的并发窗口。
    pub fn update_and_start_scan(
        self: &Arc<Self>,
        roots: Vec<String>,
        exclude_names: Vec<String>,
        exclude_paths: Vec<String>,
        cache_dir: Option<String>,
        force_full: bool,
    ) -> Result<(), String> {
        // P2-12：配置更新与扫描启动必须串行，否则并发调用可能让旧配置的扫描后启动。
        let _start_guard = self.scan_start_lock.lock();
        let cfg = {
            let mut cfg = self.config.write();
            cfg.roots = roots;
            cfg.exclude_names = exclude_names;
            cfg.exclude_paths = exclude_paths;
            if let Some(dir) = cache_dir {
                cfg.cache_dir = dir;
            }
            cfg.clone()
        };
        self.start_scan_with_config(cfg, force_full)
    }

    fn start_scan_with_config(
        self: &Arc<Self>,
        cfg: EngineConfig,
        force_full: bool,
    ) -> Result<(), String> {
        // 显式清空全部扫描范围：同步提交真正空的 store、清空 Overlay 与各类缓存并推进
        // revision/persist_version（P1-05），让全局快搜立即搜不到旧范围文件。
        if cfg.roots.is_empty() {
            return self.commit_empty_scope();
        }
        if self.index.is_empty() {
            self.restore_snapshot(&cfg);
        }

        // P2-12：剪枝基线只认「当前 store 实际对应的配置」。
        // 连续 A→B→B/C 更新时，B 的 Full 扫描尚未提交前 store 仍是 A，
        // 旧实现比较的是 EngineConfig 字段（已等于 B）从而误走 Incremental 继承 A 的剪枝结果。
        let force_full = self.scan_force_full(&cfg, force_full);
        let mode = if force_full {
            ScanMode::Full
        } else {
            ScanMode::Incremental
        };

        let prev_store = self.index.current_store();
        let snap_before = self.index.snapshot();
        let can_try_probe = mode == ScanMode::Incremental
            && !self.index.has_walk_degraded()
            && !snap_before.scanning
            && !snap_before.calibrating
            && snap_before.failed_count == 0
            && !prev_store.is_empty()
            && prev_store.config_matches_snapshot
            && self.overlay.read().total_len() < OVERLAY_COMPACT_LIMIT;

        let overlay_seq_at_start = self.overlay.read().seq();
        let gen = self.index.begin_generation();
        let job_hash = snapshot::config_hash(&cfg.roots, &cfg.exclude_names, &cfg.exclude_paths);
        // 若当前常驻索引已释放 `dir_metas` 匿名堆，增量扫描前按需从磁盘 `.meta` 读回目录时间戳供剪枝/探针。
        let prev_dir_metas = if mode == ScanMode::Incremental {
            if !prev_store.is_empty() && !prev_store.has_dir_metas() && prev_store.ro_id() != 0 {
                Self::snapshot_path_from(&cfg.cache_dir)
                    .and_then(|p| snapshot::load_dir_metas(&p, prev_store.ro_id(), prev_store.dir_count()))
            } else {
                None
            }
        } else {
            None
        };
        let has_dir_metas_for_probe = prev_store.has_dir_metas() || prev_dir_metas.is_some();

        let me_ns = Arc::clone(self);
        let me_cal = Arc::clone(self);
        let job = ScanJob::new(
            cfg.roots.clone(),
            cfg.exclude_names.clone(),
            cfg.exclude_paths.clone(),
            Arc::clone(&self.index),
            gen,
        )
        .with_mode(mode)
        .with_config_hash(job_hash)
        .with_prev_dir_metas(prev_dir_metas.clone())
        .with_callbacks(
            Box::new(move || {
                // 新 store 已提交：它不再对应某个可剪枝的快照基线；同步清空探针时间戳覆盖表。
                me_ns.prune_baseline_hash.store(0, Ordering::Release);
                me_ns.probe_dir_metas.lock().clear();
                me_ns.overlay.write().prune_before(overlay_seq_at_start);
            }),
            Box::new(move || me_cal.save_snapshot(true)),
        );

        if can_try_probe && has_dir_metas_for_probe {
            let me_probe = Arc::clone(self);
            let spawned = std::thread::Builder::new()
                .name("filesearch-probe".to_string())
                .spawn(move || {
                    // RAII 兜底守卫：探针线程任意 panic 或早退都保证释放 `scanning = true`，绝不死锁。
                    struct ProbeGuard<'a> {
                        index: &'a FileIndex,
                        gen: u64,
                        armed: bool,
                    }
                    impl Drop for ProbeGuard<'_> {
                        fn drop(&mut self) {
                            if self.armed {
                                self.index.abort_generation(self.gen);
                            }
                        }
                    }
                    let mut pguard = ProbeGuard {
                        index: &me_probe.index,
                        gen,
                        armed: true,
                    };
                    if !me_probe.try_zero_copy_probe(gen, &cfg, &prev_store, prev_dir_metas.as_deref()) {
                        // 变动超过小补丁上限或遇根级不可读：先撤防再由 ScanJob 接管同一代次的 ScanGuard。
                        pguard.armed = false;
                        job.run();
                    } else {
                        pguard.armed = false;
                    }
                });
            if let Err(err) = spawned {
                self.index.abort_generation(gen);
                return Err(format!("failed to spawn probe thread: {}", err.kind()));
            }
            return Ok(());
        }

        if let Err(err) = job.spawn() {
            self.index.abort_generation(gen);
            return Err(format!("failed to spawn scanner thread: {}", err.kind()));
        }
        Ok(())
    }

    /// V6 Layer 1 零拷贝目录探针：
    /// - 仅顺序遍历 `0..prev_store.dir_count()`（仅触碰 `dir_arena` + `dir_str_offsets` ≈ 1~2MB 与 `dir_metas` ≈ 300KB，
    ///   **0 字节触碰** `entries` / `dir_docs` / `unique_names` / `lower_arena` / `pinyin_arena` / `.meta` 条目数组）；
    /// - 0 变动 → 零拷贝直接结束，释放冷启动残留的 `prev_store.dir_metas`；
    /// - 小变动（<= 32 目录且应用后 Overlay <= 512）→ 持 `config.read()` 精准局部刷新 Overlay 并记录 `probe_dir_metas`；
    /// - 其它情况（> 32 目录 / 单目录爆发海量新文件 / 根级权限异常）→ 返回 `false` 由调用方回落全量 `ScanJob`。
    fn try_zero_copy_probe(
        &self,
        gen: u64,
        cfg: &EngineConfig,
        prev_store: &IndexStore,
        loaded_dir_metas: Option<&[(i64, i64)]>,
    ) -> bool {
        use crate::overlay::{normalize_dir_path, RefreshPolicy};
        use crate::scanner::{read_dir_mtime_ctime_result, DIR_META_SENTINEL, RACY_GUARD_SECS};
        use rustc_hash::FxHashSet;

        if self.index.generation() != gen {
            return true;
        }
        let started_ms = std::time::Instant::now();
        let probe_started_sec = (Self::now_ms() / 1000) as i64;
        let policy = RefreshPolicy::new(&cfg.roots, &cfg.exclude_names, &cfg.exclude_paths);
        let probe_overrides = self.probe_dir_metas.lock().clone();
        let ov_snap = self.overlay.read().filter_snapshot();
        let saved_at_sec = prev_store.saved_at_sec;
        let racy_threshold = saved_at_sec.saturating_sub(RACY_GUARD_SECS);
        let probe_racy_threshold = probe_started_sec.saturating_sub(RACY_GUARD_SECS);

        let mut changed_dirs: Vec<(String, Option<(i64, i64)>)> = Vec::new();
        let mut seen_changed: FxHashSet<String> = FxHashSet::default();

        // 1. 先检查全部配置根目录本身是否仍可读；根不可读时回落全量扫描走标准错误报告。
        for root in &cfg.roots {
            let norm = normalize_dir_path(root);
            if norm.is_empty() && !root.starts_with('/') {
                continue;
            }
            if read_dir_mtime_ctime_result(norm).is_err() {
                return false;
            }
        }

        // 2. 平坦遍历 `0..dir_count()`（绝不碰 `docs_in_dir` / `entries`）。
        let dir_count = prev_store.dir_count();
        for d in 0..dir_count {
            if (d & 0xFF) == 0 && self.index.generation() != gen {
                return true;
            }
            let dir_path = prev_store.dir_path(d as u32);
            if dir_path.is_empty() || !policy.allows_dir(dir_path) {
                continue;
            }
            let already_removed = ov_snap.is_removed(dir_path);
            let (pm, pc) = if let Some(&ov_meta) = probe_overrides.get(dir_path) {
                ov_meta
            } else if let Some(loaded) = loaded_dir_metas {
                loaded.get(d).copied().unwrap_or((0, 0))
            } else {
                prev_store.dir_meta(d as u32)
            };

            match read_dir_mtime_ctime_result(dir_path) {
                Ok((cm, cc)) => {
                    let has_probe_override = probe_overrides.contains_key(dir_path);
                    let same_ts = pm != 0
                        && (pm, pc) != DIR_META_SENTINEL
                        && pm == cm
                        && pc == cc;
                    let safe_racy = has_probe_override
                        || (saved_at_sec > 0 && cm < racy_threshold && cc < racy_threshold);
                    // 若目录此前在 Overlay 被标删后又重建，即使时间戳碰巧一致也必须重新刷新。
                    if !already_removed && same_ts && safe_racy {
                        continue;
                    }
                    if seen_changed.insert(dir_path.to_string()) {
                        changed_dirs.push((dir_path.to_string(), Some((cm, cc))));
                        if changed_dirs.len() > SMALL_DIFF_DIR_LIMIT {
                            return false;
                        }
                    }
                }
                Err(std::io::ErrorKind::NotFound) => {
                    // 此前已记入 Overlay tombstone 的已删目录直接跳过，避免每 60s 重复触发 NotFound。
                    if already_removed {
                        continue;
                    }
                    if seen_changed.insert(dir_path.to_string()) {
                        changed_dirs.push((dir_path.to_string(), None));
                        if changed_dirs.len() > SMALL_DIFF_DIR_LIMIT {
                            return false;
                        }
                    }
                }
                Err(_) => {
                    // 权限/IO 错误：回落完整扫描以走标准降级健康上报。
                    return false;
                }
            }
        }

        // 3. 检查此前经 Overlay 补丁新增的目录（尚未在 `prev_store` 目录表中）。
        for (extra_dir, &(pm, pc)) in &probe_overrides {
            if prev_store.dir_id_of(extra_dir).is_some() || !policy.allows_dir(extra_dir) {
                continue;
            }
            let already_removed = ov_snap.is_removed(extra_dir);
            match read_dir_mtime_ctime_result(extra_dir) {
                Ok((cm, cc)) => {
                    if !already_removed && pm != 0 && (pm, pc) != DIR_META_SENTINEL && pm == cm && pc == cc {
                        continue;
                    }
                    if seen_changed.insert(extra_dir.clone()) {
                        changed_dirs.push((extra_dir.clone(), Some((cm, cc))));
                        if changed_dirs.len() > SMALL_DIFF_DIR_LIMIT {
                            return false;
                        }
                    }
                }
                Err(std::io::ErrorKind::NotFound) => {
                    if already_removed {
                        continue;
                    }
                    if seen_changed.insert(extra_dir.clone()) {
                        changed_dirs.push((extra_dir.clone(), None));
                        if changed_dirs.len() > SMALL_DIFF_DIR_LIMIT {
                            return false;
                        }
                    }
                }
                Err(_) => return false,
            }
        }

        // 4. 0 变动快路径：零堆拷贝、零 `.ro` 缺页、直接结束！
        if changed_dirs.is_empty() {
            prev_store.release_dir_metas();
            self.index.finish_probe(gen, false);
            self.trim_mmap_pages();
            crate::log_info!(
                "probe gen={} unchanged dirs={} in {}ms",
                gen,
                dir_count,
                started_ms.elapsed().as_millis()
            );
            return true;
        }

        // 5. 递归发现变动目录下新出现的子目录（仅统计新增目录/超深保护，绝不把大目录里的未变旧文件计入上限）。
        let mut queue: std::collections::VecDeque<(String, usize)> = changed_dirs
            .iter()
            .filter_map(|(p, meta)| meta.map(|_| (p.clone(), 0usize)))
            .collect();
        while let Some((dir, depth)) = queue.pop_front() {
            if depth >= 32 {
                return false;
            }
            let rd = match std::fs::read_dir(&dir) {
                Ok(rd) => rd,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
                Err(_) => return false,
            };
            for entry_res in rd {
                let Ok(entry) = entry_res else {
                    return false;
                };
                let Some(name) = entry.file_name().to_str().map(str::to_string) else {
                    continue;
                };
                if !policy.allows_entry_basic(&dir, &name) {
                    continue;
                }
                let Ok(ft) = entry.file_type() else {
                    return false;
                };
                if ft.is_dir() {
                    let child = crate::model::join_dir_name(&dir, &name);
                    if prev_store.dir_id_of(&child).is_none()
                        && !probe_overrides.contains_key(&child)
                        && policy.allows_dir(&child)
                        && seen_changed.insert(child.clone())
                    {
                        match read_dir_mtime_ctime_result(&child) {
                            Ok(meta) => {
                                changed_dirs.push((child.clone(), Some(meta)));
                                if changed_dirs.len() > SMALL_DIFF_DIR_LIMIT {
                                    return false;
                                }
                                queue.push_back((child, depth + 1));
                            }
                            Err(std::io::ErrorKind::NotFound) => {}
                            Err(_) => return false,
                        }
                    }
                }
            }
        }

        // 6. 持 `config.read()` + 复核 `!is_stale()` 后原子应用 Overlay 补丁。
        let cfg_guard = self.config.read();
        if self.index.generation() != gen {
            return true;
        }
        let current_hash = snapshot::config_hash(
            &cfg_guard.roots,
            &cfg_guard.exclude_names,
            &cfg_guard.exclude_paths,
        );
        let expected_hash =
            snapshot::config_hash(&cfg.roots, &cfg.exclude_names, &cfg.exclude_paths);
        if current_hash != expected_hash {
            self.index.abort_generation(gen);
            return true;
        }

        let mut any_changed = false;
        {
            let mut ov = self.overlay.write();
            for (dir_path, _) in &changed_dirs {
                if ov.refresh_dir(dir_path, prev_store, &policy) {
                    any_changed = true;
                }
            }
        }
        {
            let mut pm = self.probe_dir_metas.lock();
            for (dir_path, meta_opt) in &changed_dirs {
                match meta_opt {
                    Some(m) => {
                        // 严格遵守 racy-git 2s 保护窗：同秒内被修改的目录写入哨兵，确保下轮探针复核不漏文件。
                        let stored = if m.0 >= probe_racy_threshold || m.1 >= probe_racy_threshold {
                            DIR_META_SENTINEL
                        } else {
                            *m
                        };
                        pm.insert(dir_path.clone(), stored);
                    }
                    None => {
                        pm.remove(dir_path);
                    }
                }
            }
        }
        drop(cfg_guard);

        if any_changed {
            *self.treemap_cache.lock() = None;
            *self.narrow_cache.lock() = None;
        }
        prev_store.release_dir_metas();
        self.index.finish_probe(gen, any_changed);
        self.trim_mmap_pages();
        crate::log_info!(
            "probe gen={} patched_dirs={} changed={} in {}ms",
            gen,
            changed_dirs.len(),
            any_changed,
            started_ms.elapsed().as_millis()
        );
        true
    }

    /// 是否必须以 Full 模式启动本次扫描：只有「当前 store 是从与本次配置**完全相同**的
    /// 匹配快照恢复而来」才允许 Incremental 目录剪枝（P2-12）。
    ///
    /// 依据是 `prune_baseline_hash`（store 实际对应的配置指纹），而不是 EngineConfig
    /// 的字段差异：后者在连续 A→B→B/C 更新时会把 B 的第二次更新误判为“配置未变”，
    /// 从而在 store 仍是 A 的情况下拿 A 的剪枝基线跑增量。
    fn scan_force_full(&self, cfg: &EngineConfig, force_full: bool) -> bool {
        if force_full {
            return true;
        }
        let hash = snapshot::config_hash(&cfg.roots, &cfg.exclude_names, &cfg.exclude_paths);
        let baseline = self.prune_baseline_hash.load(Ordering::Acquire);
        !(baseline != 0 && baseline == hash)
    }

    /// 提交空索引（显式空 roots 或全部目录已移出范围）。同步完成，不经过扫描线程。
    fn commit_empty_scope(self: &Arc<Self>) -> Result<(), String> {
        let had_store = !self.index.is_empty();
        let had_overlay = !self.overlay.read().is_empty();
        let had_error = self.index.snapshot().failed_count > 0
            || !self.index.error_text().is_empty();
        let gen = self.index.begin_generation();
        // 先清 Overlay 再提交空 store，避免搜索在两步之间看到“空 store + 旧 added 命中”。
        self.overlay.write().clear();
        self.probe_dir_metas.lock().clear();
        *self.treemap_cache.lock() = None;
        *self.narrow_cache.lock() = None;
        self.prune_baseline_hash.store(0, Ordering::Release);
        let changed = had_store || had_overlay || had_error;
        let cfg = self.config.read().clone();
        // 空 store 对任何配置都“有效”，但记录当前（空 roots）配置指纹，保持 (store, hash) 原子一致。
        let empty_hash = snapshot::config_hash(&cfg.roots, &cfg.exclude_names, &cfg.exclude_paths);
        if self
            .index
            .commit_namespace_with_config(gen, IndexStore::empty(), changed, empty_hash)
            .is_none()
        {
            return Err("empty scope scan superseded".to_string());
        }
        let _ = self.index.finish_calibration(gen, false);
        // 同步落盘：空 store 会移除旧的 manifest/meta/.ro，避免下次冷启动恢复旧范围。
        self.save_snapshot(true);
        Ok(())
    }

    fn snapshot_path_from(cache_dir: &str) -> Option<std::path::PathBuf> {
        if cache_dir.is_empty() {
            return None;
        }
        Some(std::path::Path::new(cache_dir).join(snapshot::SNAPSHOT_FILE))
    }

    fn restore_snapshot(&self, cfg: &EngineConfig) {
        let Some(path) = Self::snapshot_path_from(&cfg.cache_dir) else {
            return;
        };
        snapshot::cleanup_stale_temps(&path);
        let started = std::time::Instant::now();
        let hash = snapshot::config_hash(&cfg.roots, &cfg.exclude_names, &cfg.exclude_paths);
        // 配置不匹配时在解码阶段直接按 &str 过滤，零中间 String 分配。
        let Some(loaded) =
            snapshot::load_filtered(&path, hash, |p| entry_allowed_by_config(p, cfg))
        else {
            return;
        };
        let count = loaded.store.len();
        if count == 0 {
            self.prune_baseline_hash.store(0, Ordering::Release);
            return;
        }
        if self.index.restore_with_config(loaded.store, hash) {
            if loaded.config_matches {
                self.saved_config_hash.store(hash, Ordering::Release);
                self.saved_persist_version
                    .store(self.index.persist_version(), Ordering::Release);
                self.prune_baseline_hash.store(hash, Ordering::Release);
            } else {
                // 过滤重建的 store 仅包含当前配置允许的条目 → store 归属当前配置 hash；
                // 但磁盘 snapshot 仍是旧配置，不更新 saved_config_hash，下次 flush 会用新 hash 重写。
                self.prune_baseline_hash.store(0, Ordering::Release);
            }
            crate::log_info!(
                "snapshot restored {} entries in {}ms (config_match={})",
                count,
                started.elapsed().as_millis(),
                loaded.config_matches
            );
        } else {
            self.prune_baseline_hash.store(0, Ordering::Release);
        }
    }

    /// 当前 store 自己的配置指纹。生产路径上 store 与其扫描配置 hash 在 `FileIndex` 写锁内
    /// 原子发布；仅测试/手工 `commit_namespace`（hash=0）回退到 live config。
    fn snapshot_hash_for_store(&self, cfg: &EngineConfig) -> u64 {
        let store_hash = self.index.store_config_hash();
        if store_hash != 0 {
            store_hash
        } else {
            snapshot::config_hash(&cfg.roots, &cfg.exclude_names, &cfg.exclude_paths)
        }
    }

    /// 检查「当前 store 在其对应配置 hash 下」自上次成功落盘以来是否发生变化。
    fn has_unsaved_changes_for(&self, hash: u64) -> bool {
        let cur_ver = self.index.persist_version();
        let saved_hash = self.saved_config_hash.load(Ordering::Acquire);
        // 从未建过索引、配置指纹未知且未落过盘（例如未授权态切后台），无需触碰快照。
        // 注意：显式空范围提交会带非零 store hash（即使 cur_ver==0 / 内存已空），此时必须允许
        // 落盘路径执行，以清理磁盘上可能残留的旧 manifest/.ro/.meta（P2-1）。
        if cur_ver == 0 && self.index.is_empty() && saved_hash == 0 && hash == 0 {
            return false;
        }
        let cur_store = self.index.current_store();
        let need_meta_mmap = !self.index.snapshot().calibrating
            && !cur_store.is_empty()
            && !cur_store.is_meta_mapped();
        cur_ver != self.saved_persist_version.load(Ordering::Acquire)
            || hash != saved_hash
            || cur_store.metas.has_patches()
            || need_meta_mmap
    }

    /// 检查自上次成功落盘以来索引数据或（store 对应的）配置是否发生过变化。
    fn has_unsaved_changes(&self, cfg: &EngineConfig) -> bool {
        let hash = self.snapshot_hash_for_store(cfg);
        self.has_unsaved_changes_for(hash)
    }

    fn now_ms() -> u64 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0)
    }

    fn try_claim_save_slot(&self, force: bool, now: u64) -> Option<(u64, u64)> {
        let prev_last = if !force {
            let mut last = self.last_save_ms.load(Ordering::Acquire);
            loop {
                if now.saturating_sub(last) < SNAPSHOT_MIN_INTERVAL_MS {
                    return None;
                }
                match self.last_save_ms.compare_exchange_weak(
                    last,
                    now,
                    Ordering::AcqRel,
                    Ordering::Acquire,
                ) {
                    Ok(_) => break last,
                    Err(next) => last = next,
                }
            }
        } else {
            self.last_save_ms.swap(now, Ordering::AcqRel)
        };
        let seq = self.snapshot_seq.fetch_add(1, Ordering::AcqRel) + 1;
        Some((seq, prev_last))
    }

    fn rollback_save_slot(&self, seq: u64, now: u64, prev_last: u64) {
        let _ = self.snapshot_seq.compare_exchange(
            seq,
            seq.saturating_sub(1),
            Ordering::AcqRel,
            Ordering::Relaxed,
        );
        let _ = self.last_save_ms.compare_exchange(
            now,
            prev_last,
            Ordering::AcqRel,
            Ordering::Relaxed,
        );
    }

    fn write_snapshot_locked(&self, seq: u64, now: u64) {
        let _io_guard = self.snapshot_io_lock.lock();
        // 若等待锁期间已有更新的落盘请求到达，跳过旧快照，避免乱序覆盖。
        if self.snapshot_seq.load(Ordering::Acquire) != seq {
            return;
        }
        // P2-11：本次扫描遭遇不可读目录（已保留旧子树）时，不把不完整结果写成快照。
        if self.index.has_walk_degraded() {
            crate::log_info!("snapshot skipped: scan had unreadable directories");
            return;
        }
        let cfg = self.config.read().clone();
        let Some(path) = Self::snapshot_path_from(&cfg.cache_dir) else {
            return;
        };
        // 在取 store 之前先采样版本号：保存期间并发发生的校准写入会使 persist_version > snap_ver，
        // 保证后续落盘不会被误跳过。
        let snap_ver = self.index.persist_version();
        // 关键修复（P1 新发现）：快照必须使用 **store 自己的配置指纹**，且与 store 在同一把
        // 读锁内取齐。若 live config 已更新为待提交的新配置 B、而 store 仍是旧配置 A
        // （owns/校准中/全部根失败时），绝不能把 A 写成 config_hash=B —— 否则下次冷启动
        // 会认为 A 的条目满足 B 的 roots/excludes 而跳过 entry_allowed_by_config 过滤。
        // 此时以 A 的 hash 落盘（或按 unsaved 判断跳过）；B 的扫描提交后会把 store+hash
        // 原子切换为 B，下一次 flush 再写 B。
        let (store, store_hash, meta_base_gen, calibrating) = self.index.store_for_snapshot();
        let live_hash = snapshot::config_hash(&cfg.roots, &cfg.exclude_names, &cfg.exclude_paths);
        let hash = if store_hash != 0 { store_hash } else { live_hash };
        if !self.has_unsaved_changes_for(hash) {
            return;
        }
        let allow_meta_mmap = !calibrating;
        let expected_write_seq = store.metas.write_seq();
        let started = std::time::Instant::now();
        match snapshot::save_v5_ro_and_meta(
            &path,
            &store,
            hash,
            now as i64,
            allow_meta_mmap,
            meta_base_gen,
        ) {
            Ok(outcome) => {
                self.saved_persist_version
                    .fetch_max(snap_ver, Ordering::AcqRel);
                self.saved_config_hash.store(hash, Ordering::Release);
                if let Some(mapped) = outcome.swapped_store {
                    let entry_count = store.len();
                    let new_ro_id = outcome.ro_id;
                    let new_meta_id = outcome.meta_id;
                    let ro_guard_ref = mapped.mmap_guard_cloned();
                    let meta_guard_ref = mapped.metas.mmap_guard_cloned();
                    let swapped = self.index.swap_mapped_store(
                        &store.metas,
                        expected_write_seq,
                        meta_base_gen,
                        mapped,
                    );
                    // 显式先释放旧 Owned `Arc<IndexStore>`，并通知内核回收刚校验/落盘 page-in 的
                    // 只读 mmap 干净页（MADV_DONTNEED），使首次扫描落盘后 RSS 及时回落。
                    drop(store);
                    if swapped {
                        snapshot::cleanup_stale_files_keeping(&path, new_ro_id, new_meta_id);
                        if !calibrating {
                            // 完整校准快照已原子落盘：登记本配置为后续增量刷新基线（P2-12 仍严格校验 hash 一致）。
                            self.prune_baseline_hash.store(hash, Ordering::Release);
                            self.index.current_store().trim_memory();
                            purge_allocator_pages();
                        }
                    } else {
                        // 落盘期间已有更新一代或并发水合提交：标记本次过期的 .ro/.meta 文件延迟清理
                        if let Some(g) = ro_guard_ref {
                            g.mark_delete_on_drop();
                        }
                        if let Some(g) = meta_guard_ref {
                            g.mark_delete_on_drop();
                        }
                    }
                    crate::log_info!(
                        "snapshot v5 saved {} entries in {}ms (mapped_swap={}, meta_mmap={})",
                        entry_count,
                        started.elapsed().as_millis(),
                        swapped,
                        allow_meta_mmap
                    );
                } else if let Some(mapped_meta) = outcome.mapped_meta {
                    let entry_count = store.len();
                    let ro_id = outcome.ro_id;
                    let meta_id = outcome.meta_id;
                    let meta_guard_ref = mapped_meta.mmap_guard_cloned();
                    let swapped = self.index.swap_mapped_meta(
                        ro_id,
                        meta_base_gen,
                        &store.metas,
                        expected_write_seq,
                        mapped_meta,
                        true,
                    );
                    drop(store);
                    if swapped {
                        snapshot::cleanup_stale_files_keeping(&path, ro_id, meta_id);
                        self.prune_baseline_hash.store(hash, Ordering::Release);
                        self.index.current_store().trim_memory();
                        purge_allocator_pages();
                    } else if let Some(g) = meta_guard_ref {
                        g.mark_delete_on_drop();
                    }
                    crate::log_info!(
                        "snapshot v5 meta swapped {} entries in {}ms (swapped={})",
                        entry_count,
                        started.elapsed().as_millis(),
                        swapped
                    );
                } else {
                    let entry_count = store.len();
                    if !calibrating {
                        store.trim_memory();
                    }
                    crate::log_info!(
                        "snapshot v5 meta saved {} entries in {}ms",
                        entry_count,
                        started.elapsed().as_millis()
                    );
                }
            }
            Err(err) => crate::log_warn!("snapshot save failed: kind={:?}", err.kind()),
        }
    }

    /// 退后台/托盘闲置时清扫非必要运行期缓存（收窄命中集、空间分布聚合树），
    /// 并通知内核回收只读 `mmap` 干净页与底层分配器空闲页，压低常驻 RSS。
    pub fn trim_memory(&self) {
        *self.narrow_cache.lock() = None;
        *self.treemap_cache.lock() = None;
        self.index.current_store().trim_memory();
        purge_allocator_pages();
    }

    /// 前台空闲轻回收（V6 Layer 3）：
    /// 仅在无活跃搜索/空间分布建树读者时，通知内核卸下只读 `.ro`/`.meta` `mmap` 干净页并归还分配器空闲页；
    /// 保留 `narrow_cache` 与 `treemap_cache`，兼得前台低 RSS 与继续打字/缩放零卡顿。
    pub fn trim_mmap_pages(&self) {
        if self.active_readers.load(Ordering::Acquire) > 0 {
            return;
        }
        self.index.current_store().trim_memory();
        purge_allocator_pages();
    }

    /// 异步落盘（供扫描线程回调使用），通过 `snapshot_io_lock` + `snapshot_seq` 保证顺序不倒挂。
    pub fn save_snapshot(self: &Arc<Self>, force: bool) {
        if self.index.has_walk_degraded() {
            return;
        }
        {
            let cfg = self.config.read();
            if cfg.cache_dir.is_empty() || !self.has_unsaved_changes(&cfg) {
                return;
            }
        }
        let now = Self::now_ms();
        let Some((seq, prev_last)) = self.try_claim_save_slot(force, now) else {
            return;
        };
        let me = Arc::clone(self);
        let spawned = std::thread::Builder::new()
            .name("filesearch-snapshot".to_string())
            .spawn(move || me.write_snapshot_locked(seq, now));
        if spawned.is_err() {
            self.rollback_save_slot(seq, now, prev_last);
            crate::log_warn!("snapshot thread spawn failed");
        }
    }

    /// 同步落盘（供 `flushSnapshot` 在应用退后台前调用，无变更时 O(1) 直接跳过）。
    pub fn flush_snapshot_sync(&self) {
        if self.index.has_walk_degraded() {
            return;
        }
        {
            let cfg = self.config.read();
            if cfg.cache_dir.is_empty() || !self.has_unsaved_changes(&cfg) {
                return;
            }
        }
        let now = Self::now_ms();
        if let Some((seq, _)) = self.try_claim_save_slot(true, now) {
            self.write_snapshot_locked(seq, now);
        }
    }

    #[cfg(test)]
    pub fn search(
        &self,
        query: &str,
        type_mask: u32,
        limit: usize,
        spec: SortSpec,
        exts: &[String],
    ) -> (QueryResult, IndexSnapshot) {
        self.search_with_mode(query, type_mask, limit, spec, exts, SearchMode::Primary, 0)
    }

    pub fn bump_search_seq(&self, lane: u32, seq: u64) {
        let lane = normalize_search_lane(lane);
        self.search_lanes[lane].fetch_max(seq, Ordering::AcqRel);
    }

    pub fn refresh_dir(&self, dir_path: &str) -> bool {
        // P2-2：从策略构造到 Overlay 写入完成，全程持有 config 读锁。
        // 否则 updateScanRoots(B) 可在 clone 之后、overlay.write 之前插入：旧策略 A 写入的
        // overlay 条目会拿到比 B 扫描起点更大的 seq，从而躲过 prune_before 永久泄漏。
        let cfg_guard = self.config.read();
        let cfg = cfg_guard.clone();
        // P1-02：refreshDir 必须服从当前 EngineConfig —— 不在任何授权根内/被隐藏或排除的
        // 路径一律忽略，避免旧根回调或任意绝对路径把越界条目写进 Overlay。
        let policy = crate::overlay::RefreshPolicy::new(
            &cfg.roots,
            &cfg.exclude_names,
            &cfg.exclude_paths,
        );
        if !policy.allows_dir(dir_path) {
            return false;
        }
        #[cfg(test)]
        {
            let hook = self.refresh_policy_hook.lock().clone();
            if let Some(hook) = hook {
                hook();
            }
        }
        let store = self.index.current_store();
        let changed = self.overlay.write().refresh_dir(dir_path, &store, &policy);
        if changed {
            *self.treemap_cache.lock() = None;
            *self.narrow_cache.lock() = None;
            self.index.bump_revision();
        }
        drop(cfg_guard);
        changed
    }

    /// 主动从内存索引与空间分布中移除已删除的文件或整个目录子树，无需等待下次扫描。
    pub fn remove_indexed_path(&self, path: &str, is_dir: bool) {
        let clean = if path.len() > 1 {
            path.trim_end_matches(['/', '\\'])
        } else {
            path
        };
        if clean.is_empty() {
            return;
        }
        {
            let mut ov = self.overlay.write();
            if is_dir {
                ov.record_removed_dir(clean);
            } else {
                ov.record_removed(clean);
            }
        }
        if is_dir {
            self.probe_dir_metas
                .lock()
                .retain(|k, _| k != clean && !crate::overlay::is_descendant_path(k, clean));
        }
        *self.treemap_cache.lock() = None;
        *self.narrow_cache.lock() = None;
        self.index.bump_revision();
    }

    #[allow(clippy::too_many_arguments)]
    pub fn search_with_mode(
        &self,
        query: &str,
        type_mask: u32,
        limit: usize,
        spec: SortSpec,
        exts: &[String],
        mode: SearchMode,
        utc_offset_sec: i64,
    ) -> (QueryResult, IndexSnapshot) {
        self.search_with_seq(query, type_mask, limit, spec, exts, mode, utc_offset_sec, None)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn search_with_seq(
        &self,
        query: &str,
        type_mask: u32,
        limit: usize,
        spec: SortSpec,
        exts: &[String],
        mode: SearchMode,
        utc_offset_sec: i64,
        seq: Option<u64>,
    ) -> (QueryResult, IndexSnapshot) {
        self.search_with_seq_lane(
            query,
            type_mask,
            limit,
            spec,
            exts,
            mode,
            utc_offset_sec,
            seq,
            0,
        )
    }

    /// 带窗口泳道的异步搜索入口：`lane` 0 = 主窗，1 = 快搜。
    /// 仅当**同一泳道**出现更大的请求序号时才取消本次搜索（P2-02）。
    #[allow(clippy::too_many_arguments)]
    pub fn search_with_seq_lane(
        &self,
        query: &str,
        type_mask: u32,
        limit: usize,
        spec: SortSpec,
        exts: &[String],
        mode: SearchMode,
        utc_offset_sec: i64,
        seq: Option<u64>,
        lane: u32,
    ) -> (QueryResult, IndexSnapshot) {
        let _reader_guard = ActiveReaderGuard::enter(&self.active_readers);
        let lane = normalize_search_lane(lane);
        let (store, gen, snap) = self.index.store_with_snapshot();
        let now_sec = (Self::now_ms() / 1000) as i64;

        let within: Option<Arc<Vec<u32>>> = if mode == SearchMode::Primary && can_narrow_query(query) {
            let guard = self.narrow_cache.lock();
            guard.as_ref().and_then(|cached| {
                if Weak::ptr_eq(&cached.index, &Arc::downgrade(&store))
                    && cached.type_mask == type_mask
                    && cached.exts == exts
                    && refines_query(&cached.query, query)
                {
                    Some(Arc::clone(&cached.ids))
                } else {
                    None
                }
            })
        } else {
            None
        };

        let collect_matched = mode == SearchMode::Primary && can_store_narrow(query);
        let cancel_fn = || {
            seq.is_some_and(|s| self.search_lanes[lane].load(Ordering::Acquire) > s)
        };
        let overlay_guard = self.overlay.read();
        let opts = SearchOptions {
            query,
            type_mask,
            limit,
            spec,
            exts,
            mode,
            now_sec,
            utc_offset_sec,
            within: within.as_deref().map(Vec::as_slice),
            collect_matched,
            cancel: seq.map(|_| &cancel_fn as &(dyn Fn() -> bool + Sync)),
            overlay: Some(&*overlay_guard),
        };
        let mut result = crate::query::search_with_options(&store, gen, &opts);
        drop(overlay_guard);

        if !result.cancelled && collect_matched {
            if let Some(ids) = result.matched_ids.take() {
                *self.narrow_cache.lock() = Some(NarrowCacheEntry {
                    index: Arc::downgrade(&store),
                    query: query.trim().to_string(),
                    type_mask,
                    exts: exts.to_vec(),
                    ids: Arc::new(ids),
                });
            }
        }

        (result, snap)
    }

    /// 空间分布布局：聚合树按代次/校准进度/根目录缓存，布局本身 O(可见节点)。
    ///
    /// 不写任何路径日志：目录名属于用户隐私。
    pub fn compute_treemap(
        &self,
        root_path: &str,
        width: f32,
        height: f32,
        max_depth: u32,
        metric: Metric,
    ) -> TreemapResult {
        let _reader_guard = ActiveReaderGuard::enter(&self.active_readers);
        let (store, gen, snapshot) = self.index.store_with_snapshot();
        let roots = self.config.read().roots.clone();
        let overlay_seq = self.overlay.read().seq();
        let key = treemap::make_cache_key(&store, gen, &snapshot, &roots, overlay_seq);
        let mut guard = self.treemap_cache.lock();
        let stale = guard.as_ref().map_or(true, |cache| !cache.is_fresh(key));
        if stale {
            // 先释放旧缓存再建新缓存，防止大索引重建瞬间双倍峰值内存。
            *guard = None;
            let ov = self.overlay.read();
            *guard = Some(TreemapCache::build_with_overlay(
                Arc::clone(&store),
                &roots,
                key,
                Some(&*ov),
            ));
            drop(ov);
            // 聚合树已建完：立刻释放建树期间通读 `.ro`/`.meta` 换入的只读 mmap 干净页，压低空间分析峰值 RSS。
            if !snapshot.calibrating {
                store.trim_memory();
            }
        }
        guard
            .as_ref()
            .expect("cache was just built")
            .layout(root_path, width, height, max_depth, metric)
    }

    pub fn hydrate_paths(&self, paths: &[String]) -> Vec<Hydrated> {
        use crate::file_kind::KIND_FOLDER;

        let (store, gen) = self.index.store_with_gen();
        if store.is_empty() {
            return Vec::new();
        }
        let (mut out, mutated) = crate::hydrate::hydrate_paths(&store, paths, gen);
        if mutated {
            self.index.bump_persist_version();
        }
        let missing: Vec<(String, bool)> = out
            .iter()
            .filter(|h| h.not_found)
            .map(|h| {
                let is_dir = store
                    .find_by_path(&h.path)
                    .is_some_and(|idx| store.kind(idx) == KIND_FOLDER);
                (h.path.clone(), is_dir)
            })
            .collect();
        if !missing.is_empty() {
            let mut ov = self.overlay.write();
            for (p, is_dir) in &missing {
                if *is_dir {
                    // P1-03：目录 ENOENT 必须隐藏整棵子树，而不是只隐藏目录自身。
                    ov.record_removed_dir(p);
                } else {
                    ov.record_removed(p);
                }
            }
            self.index.bump_revision();
        }
        // P2-05 / P2-07：水合写入新 size/mtime 或发现缺失时，Treemap 与 narrow 缓存必须失效。
        if mutated || !missing.is_empty() {
            *self.treemap_cache.lock() = None;
            *self.narrow_cache.lock() = None;
            if mutated && missing.is_empty() {
                self.index.bump_revision();
            }
        }
        // P3：同代第二次水合时 hydrate 层因 is_live_attempted 直接返回（not_found=false）；
        // 用 Overlay 的隐藏状态补回 not_found，保证目录/文件重复水合仍能通知 UI 摘除。
        if !out.is_empty() {
            let ov = self.overlay.read();
            for h in out.iter_mut() {
                if !h.not_found && ov.is_removed(&h.path) {
                    h.not_found = true;
                }
            }
        }
        out
    }
}

/// 校验快照条目是否仍处于当前配置的授权根目录内且未被排除。
fn entry_allowed_by_config(path: &str, cfg: &EngineConfig) -> bool {
    // P1-06 + P3-13：逐个候选授权根判断。excludePaths 只在其所属 root 之下生效；
    // excludeNames 只检查**相对匹配 root 的路径片段**（不含 root 自身及其祖先段），
    // 因此把祖先段名（如 `Users`）加入排除名单不会再在快照恢复时过滤掉全部条目，
    // 显式回选的嵌套 root（排除父目录后回选子目录）也不会被祖先排除规则误删。
    for root in &cfg.roots {
        let r = root.trim_end_matches(['/', '\\']);
        let r = if r.is_empty() && root.starts_with('/') {
            "/"
        } else {
            r
        };
        if r.is_empty() || !crate::scanner::is_same_or_under(path, r) {
            continue;
        }
        let excluded_by_path = cfg.exclude_paths.iter().any(|ex| {
            let e = ex.trim_end_matches(['/', '\\']);
            if e.is_empty() || e == r {
                return false;
            }
            crate::scanner::is_same_or_under(e, r) && crate::scanner::is_same_or_under(path, e)
        });
        if excluded_by_path {
            continue;
        }
        let rest = if r == "/" {
            path.strip_prefix('/').unwrap_or(path)
        } else {
            path.strip_prefix(r).unwrap_or("").trim_start_matches(['/', '\\'])
        };
        // P3：扫描器只按目录名应用 excludeNames（文件 basename 不受影响）。
        // 快照过滤只有 path 没有 kind：最后一个片段是条目自身，跳过它；但相对 root 的
        // 中间目录段（归档的根相对目录）仍全部检查，祖先段/root 自身不检查。
        let mut segments: Vec<&str> = rest
            .split(['/', '\\'])
            .filter(|seg| !seg.is_empty())
            .collect();
        segments.pop();
        let excluded_by_name = segments
            .iter()
            .any(|seg| crate::blacklist::is_excluded_name(seg, &cfg.exclude_names));
        if excluded_by_name {
            continue;
        }
        return true;
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::query::SortField;
    use std::path::PathBuf;
    use crate::model::IndexBuilder;

    #[test]
    fn flush_snapshot_skips_when_index_unchanged() {
        let cache = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("target/test-tmp")
            .join(format!("engine_flush_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&cache);
        std::fs::create_dir_all(&cache).unwrap();
        let snap_path = cache.join(snapshot::MANIFEST_FILE);

        let engine = SearchEngine::new();
        {
            let mut cfg = engine.config.write();
            cfg.roots = vec!["/a".to_string()];
            cfg.cache_dir = cache.to_string_lossy().into_owned();
        }
        // 未建索引的空引擎退后台不写空快照。
        engine.flush_snapshot_sync();
        assert!(!snap_path.exists());

        // 提交一代索引后首次 flush 写盘成功。
        let g = engine.index.begin_generation();
        let mut b = IndexBuilder::with_capacity(1);
        b.push_path("/a/hello.txt", 1, 10, 100);
        engine.index.commit_namespace(g, b.finish(), true).unwrap();
        engine.index.finish_calibration(g, true);

        engine.flush_snapshot_sync();
        assert!(snap_path.exists());

        // 把磁盘上的快照删掉，再调一次 flush：因为内存 persist_version 与 config_hash 未变，应 O(1) 跳过不重写真文件。
        std::fs::remove_file(&snap_path).unwrap();
        engine.flush_snapshot_sync();
        assert!(!snap_path.exists(), "无变更时重复退后台不应再次写盘");

        // 一旦有新的元数据写入（bump_persist_version），下次 flush 必须再次落盘。
        engine.index.bump_persist_version();
        engine.flush_snapshot_sync();
        assert!(snap_path.exists());

        let _ = std::fs::remove_dir_all(&cache);
    }

    #[test]
    fn treemap_cache_reuses_across_layout_params_and_invalidates_on_gen() {
        use crate::file_kind::KIND_DOCUMENT;

        let engine = SearchEngine::new();
        {
            let mut cfg = engine.config.write();
            cfg.roots = vec!["/a".to_string()];
        }
        let g1 = engine.index.begin_generation();
        let mut b = IndexBuilder::with_capacity(1);
        b.push_path("/a/one.txt", KIND_DOCUMENT, 10, 0);
        engine.index.commit_namespace(g1, b.finish(), true).unwrap();
        engine.index.finish_calibration(g1, true);

        let first = engine.compute_treemap("", 800.0, 600.0, 3, Metric::Bytes);
        assert_eq!(first.total_bytes, 10);
        assert_eq!(first.total_files, 1);
        let key1 = engine.treemap_cache.lock().as_ref().unwrap().key();

        // 视口、下钻路径、metric、depth 变化都必须命中同一份聚合树。
        engine.compute_treemap("/a", 320.0, 240.0, 1, Metric::Files);
        engine.compute_treemap("", 1024.0, 768.0, 4, Metric::Bytes);
        assert_eq!(engine.treemap_cache.lock().as_ref().unwrap().key(), key1);

        // 换代后必须重建。
        let g2 = engine.index.begin_generation();
        let mut b2 = IndexBuilder::with_capacity(2);
        b2.push_path("/a/one.txt", KIND_DOCUMENT, 10, 0);
        b2.push_path("/a/two.txt", KIND_DOCUMENT, 20, 0);
        engine.index.commit_namespace(g2, b2.finish(), true).unwrap();
        engine.index.finish_calibration(g2, true);
        engine.compute_treemap("", 800.0, 600.0, 3, Metric::Bytes);
        let key2 = engine.treemap_cache.lock().as_ref().unwrap().key();
        assert_ne!(key2, key1);

        // 校准进度跨过 256 条目桶也要重建。
        let g3 = engine.index.begin_generation();
        let mut b3 = IndexBuilder::with_capacity(300);
        for i in 0..300 {
            b3.push_path(&format!("/a/f{i}.txt"), KIND_DOCUMENT, 1, 0);
        }
        engine.index.commit_namespace(g3, b3.finish(), true).unwrap();
        engine.compute_treemap("", 800.0, 600.0, 3, Metric::Bytes);
        let key3 = engine.treemap_cache.lock().as_ref().unwrap().key();
        engine.index.advance_calibration(g3, 256, true);
        engine.compute_treemap("", 800.0, 600.0, 3, Metric::Bytes);
        let key4 = engine.treemap_cache.lock().as_ref().unwrap().key();
        assert_ne!(key4, key3, "校准进度跨桶必须触发重建");
    }

    #[test]
    fn hydrate_enoent_marks_overlay_removed_and_hides_from_search() {
        use crate::file_kind::{KIND_ALL, KIND_DOCUMENT};

        let engine = SearchEngine::new();
        let missing = "/nonexistent_snapfind_dir_12345/ghost_report.pdf";
        let g = engine.index.begin_generation();
        let mut b = IndexBuilder::with_capacity(1);
        b.push_path(missing, KIND_DOCUMENT, 0, 0);
        engine.index.commit_namespace(g, b.finish(), false).unwrap();

        let (before, _) = engine.search_with_mode(
            "ghost_report",
            KIND_ALL,
            10,
            SortSpec::new(SortField::Mtime, false),
            &[],
            SearchMode::Primary,
            0,
        );
        assert_eq!(before.total_matched, 1);

        let hydrated = engine.hydrate_paths(&[missing.to_string()]);
        assert_eq!(hydrated.len(), 1);
        assert!(hydrated[0].not_found);
        // P3：同代第二次水合（命中 is_live_attempted 快速路径）也必须继续返回 not_found。
        let hydrated_again = engine.hydrate_paths(&[missing.to_string()]);
        assert_eq!(hydrated_again.len(), 1);
        assert!(
            hydrated_again[0].not_found,
            "second hydrate in the same generation must keep not_found=true"
        );

        let (after, _) = engine.search_with_mode(
            "ghost_report",
            KIND_ALL,
            10,
            SortSpec::new(SortField::Mtime, false),
            &[],
            SearchMode::Primary,
            0,
        );
        assert_eq!(after.total_matched, 0, "ENOENT file must be auto-hidden via Overlay");
    }

    #[test]
    fn remove_indexed_path_updates_search_and_treemap() {
        use crate::file_kind::{KIND_ALL, KIND_DOCUMENT, KIND_FOLDER};

        let engine = SearchEngine::new();
        {
            let mut cfg = engine.config.write();
            cfg.roots = vec!["/root".to_string()];
        }
        let g = engine.index.begin_generation();
        let mut b = IndexBuilder::with_capacity(4);
        b.push_path("/root/keep.txt", KIND_DOCUMENT, 100, 10);
        b.push_path("/root/sub", KIND_FOLDER, 0, 10);
        b.push_path("/root/sub/a.pdf", KIND_DOCUMENT, 200, 10);
        b.push_path("/root/sub/nested/b.pdf", KIND_DOCUMENT, 300, 10);
        engine.index.commit_namespace(g, b.finish(), true).unwrap();
        engine.index.finish_calibration(g, true);

        assert_eq!(engine.compute_treemap("", 800.0, 600.0, 3, Metric::Bytes).total_bytes, 600);

        // 删除整个目录 /root/sub：搜索与空间分布必须瞬间全部移除子孙
        engine.remove_indexed_path("/root/sub", true);
        let (res, _) = engine.search_with_mode(
            "pdf",
            KIND_ALL,
            10,
            SortSpec::new(SortField::Mtime, false),
            &[],
            SearchMode::Primary,
            0,
        );
        assert_eq!(res.total_matched, 0);
        let tm = engine.compute_treemap("", 800.0, 600.0, 3, Metric::Bytes);
        assert_eq!(tm.total_bytes, 100);
        assert_eq!(tm.total_files, 1);
    }

    fn scratch(tag: &str) -> PathBuf {
        use std::sync::atomic::AtomicUsize;
        static SEQ: AtomicUsize = AtomicUsize::new(0);
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("target/test-tmp")
            .join(format!(
                "engine_{tag}_{}_{}",
                std::process::id(),
                SEQ.fetch_add(1, Ordering::Relaxed)
            ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn wait_scan_settled(engine: &SearchEngine, timeout_ms: u64) -> IndexSnapshot {
        let started = std::time::Instant::now();
        loop {
            let snap = engine.index.snapshot();
            if !snap.scanning && !snap.calibrating {
                return snap;
            }
            if started.elapsed().as_millis() > u128::from(timeout_ms) {
                panic!("scan did not settle within {timeout_ms}ms: {snap:?}");
            }
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
    }

    /// P1-05：显式清空全部扫描范围必须真正提交空 store，清 Overlay / Treemap / narrow cache，
    /// 推进 revision/persist_version，使旧范围文件立即不可搜。
    #[test]
    fn empty_scope_commits_truly_empty_store_and_clears_caches() {
        use crate::file_kind::{KIND_ALL, KIND_DOCUMENT};

        let engine = Arc::new(SearchEngine::new());
        {
            let mut cfg = engine.config.write();
            cfg.roots = vec!["/root".to_string()];
        }
        let g = engine.index.begin_generation();
        let mut b = IndexBuilder::with_capacity(3);
        b.push_path("/root/keep.txt", KIND_DOCUMENT, 100, 10);
        b.push_path("/root/sub/a.pdf", KIND_DOCUMENT, 50, 10);
        engine.index.commit_namespace(g, b.finish(), true).unwrap();
        engine.index.finish_calibration(g, true);
        engine.overlay.write().record_added(
            "/root/overlay_added.md".to_string(),
            KIND_DOCUMENT,
            10,
            10,
        );
        engine.index.bump_revision();
        // 预热 Treemap 与 narrow cache。
        let before_tm = engine.compute_treemap("", 800.0, 600.0, 3, Metric::Bytes);
        // 2 个主索引文件 + 1 个 Overlay 新增条目（P2-07：Treemap 已包含 overlay added）
        assert_eq!(before_tm.total_files, 3);
        let (before_search, _) = engine.search_with_mode(
            "keep",
            KIND_ALL,
            10,
            SortSpec::new(SortField::Mtime, false),
            &[],
            SearchMode::Primary,
            0,
        );
        assert_eq!(before_search.total_matched, 1);
        assert!(engine.narrow_cache.lock().is_some());

        let rev_before = engine.index.revision();
        let persist_before = engine.index.persist_version();
        engine
            .update_and_start_scan(vec![], vec![], vec![], None, false)
            .unwrap();

        let snap = engine.index.snapshot();
        assert_eq!(snap.count, 0, "store must be truly empty");
        assert!(!snap.scanning && !snap.calibrating);
        assert!(snap.revision > rev_before, "revision must advance to notify UI");
        assert!(
            engine.index.persist_version() > persist_before,
            "persist_version must advance so empty state can persist"
        );
        assert!(engine.overlay.read().is_empty(), "overlay must be cleared");
        assert!(engine.narrow_cache.lock().is_none());
        assert!(engine.treemap_cache.lock().is_none());
        assert_eq!(
            engine.compute_treemap("", 800.0, 600.0, 3, Metric::Bytes).total_files,
            0
        );
        let (after, _) = engine.search_with_mode(
            "keep",
            KIND_ALL,
            10,
            SortSpec::new(SortField::Mtime, false),
            &[],
            SearchMode::Primary,
            0,
        );
        assert_eq!(after.total_matched, 0, "old files must not be searchable after clearing scope");
        let (_, _, error) = engine.status();
        assert_eq!(error, "");
    }

    /// P2-12：剪枝基线由 store 实际对应的配置指纹决定；连续 A→B→B/C 更新不得复用 A 的基线。
    #[test]
    fn rapid_config_updates_do_not_reuse_old_prune_baseline() {
        let engine = SearchEngine::new();
        let root = scratch("rapid_cfg");
        let root_str = root.to_string_lossy().into_owned();

        let cfg_a = EngineConfig {
            roots: vec![root_str.clone()],
            exclude_names: vec![],
            exclude_paths: vec![],
            cache_dir: String::new(),
        };
        let cfg_b = EngineConfig {
            roots: vec![root_str.clone()],
            exclude_names: vec!["drop".to_string()],
            exclude_paths: vec![],
            cache_dir: String::new(),
        };
        let hash_a = snapshot::config_hash(&cfg_a.roots, &cfg_a.exclude_names, &cfg_a.exclude_paths);
        let hash_b = snapshot::config_hash(&cfg_b.roots, &cfg_b.exclude_names, &cfg_b.exclude_paths);

        // 模拟：从配置 A 的匹配快照恢复（store 仍是 A 的内容）。
        engine.prune_baseline_hash.store(hash_a, Ordering::Release);
        assert!(
            !engine.scan_force_full(&cfg_a, false),
            "same config as restored snapshot may use incremental pruning"
        );
        assert!(
            engine.scan_force_full(&cfg_b, false),
            "config B differs from restored A: must run Full"
        );

        // B 的 Full 扫描尚未提交时再次更新为 B：EngineConfig 字段已等于 B，
        // 但 store 仍是 A，必须仍然走 Full（旧实现会在这里误走 Incremental）。
        {
            let mut cfg = engine.config.write();
            *cfg = cfg_b.clone();
        }
        assert!(
            engine.scan_force_full(&cfg_b, false),
            "consecutive B update while store is still A must stay Full"
        );
        // 更新为 C（同样不同）也必须 Full。
        let cfg_c = EngineConfig {
            roots: vec![root_str.clone()],
            exclude_names: vec!["other".to_string()],
            exclude_paths: vec![],
            cache_dir: String::new(),
        };
        assert!(engine.scan_force_full(&cfg_c, false));

        // B 提交后（新 store 已不属于任何可剪枝快照基线）仍必须 Full。
        engine.prune_baseline_hash.store(0, Ordering::Release);
        assert!(engine.scan_force_full(&cfg_b, false));

        // 若未来从 B 的匹配快照恢复，B 才可 Incremental，且不会与 A 混用。
        engine.prune_baseline_hash.store(hash_b, Ordering::Release);
        assert!(!engine.scan_force_full(&cfg_b, false));
        assert!(engine.scan_force_full(&cfg_a, false));
        assert_ne!(hash_a, hash_b);

        let _ = std::fs::remove_dir_all(&root);
    }

    /// P2-13 / P2-11（engine 级）：全部根不可读时保留旧 store、revision 不推进、error/failedCount 上报；
    /// 之后成功扫描清空错误。
    #[test]
    fn all_roots_failed_keeps_old_store_and_reports_status() {
        use crate::file_kind::{KIND_ALL, KIND_DOCUMENT};

        let engine = Arc::new(SearchEngine::new());
        let missing = scratch("all_failed").join("missing_root");
        let missing_str = missing.to_string_lossy().into_owned();
        {
            let mut cfg = engine.config.write();
            cfg.roots = vec![missing_str.clone()];
        }
        // 先放入一份“旧的好索引”。
        let g = engine.index.begin_generation();
        let mut b = IndexBuilder::with_capacity(2);
        b.push_path("/old/keep.txt", KIND_DOCUMENT, 10, 10);
        engine.index.commit_namespace(g, b.finish(), true).unwrap();
        engine.index.finish_calibration(g, true);
        let rev_before = engine.index.revision();

        engine
            .update_and_start_scan(vec![missing_str.clone()], vec![], vec![], None, false)
            .unwrap();
        let snap = wait_scan_settled(&engine, 5_000);
        assert_eq!(snap.count, 1, "old good store must be kept");
        assert_eq!(snap.revision, rev_before, "failed all-roots scan must not bump revision");
        assert!(snap.failed_count >= 1);
        let (_, _, error) = engine.status();
        assert!(error.starts_with("all roots failed: "), "error={error}");
        let (res, _) = engine.search_with_mode(
            "keep",
            KIND_ALL,
            10,
            SortSpec::new(SortField::Mtime, false),
            &[],
            SearchMode::Primary,
            0,
        );
        assert_eq!(res.total_matched, 1, "old store stays searchable (P2-11)");

        // 换成真实存在的根：成功后 error/failedCount 清空。
        let root = scratch("all_failed_ok");
        std::fs::write(root.join("ok.txt"), b"ok").unwrap();
        let root_str = root.to_string_lossy().into_owned();
        engine
            .update_and_start_scan(vec![root_str], vec![], vec![], None, true)
            .unwrap();
        let snap2 = wait_scan_settled(&engine, 5_000);
        assert_eq!(snap2.failed_count, 0);
        let (_, _, error2) = engine.status();
        assert_eq!(error2, "");
        assert!(engine
            .search_with_mode(
                "ok",
                KIND_ALL,
                10,
                SortSpec::new(SortField::Mtime, false),
                &[],
                SearchMode::Primary,
                0,
            )
            .0
            .total_matched
            >= 1);

        let _ = std::fs::remove_dir_all(&root);
    }

    /// P2-11：扫描遭遇不可读目录（walk_degraded）时禁止写快照；健康后正常落盘。
    #[test]
    fn degraded_scan_never_overwrites_snapshot() {
        use crate::file_kind::KIND_DOCUMENT;

        let cache = scratch("degraded_snap");
        let snap_file = cache.join(snapshot::SNAPSHOT_FILE);
        let snap_manifest = cache.join(snapshot::MANIFEST_FILE);
        let engine = SearchEngine::new();
        {
            let mut cfg = engine.config.write();
            cfg.roots = vec!["/a".to_string()];
            cfg.cache_dir = cache.to_string_lossy().into_owned();
        }
        let g = engine.index.begin_generation();
        let mut b = IndexBuilder::with_capacity(2);
        b.push_path("/a/keep.txt", KIND_DOCUMENT, 10, 10);
        engine.index.commit_namespace(g, b.finish(), true).unwrap();
        engine.index.report_scan_health(g, 1, "partial scan: 1 failed (dirs 1, stat 0)".to_string(), true);
        engine.flush_snapshot_sync();
        assert!(
            !snap_manifest.exists(),
            "degraded scan must not write/replace snapshot"
        );
        assert!(!snap_file.exists());

        engine.index.report_scan_health(g, 0, String::new(), false);
        engine.flush_snapshot_sync();
        assert!(snap_manifest.exists(), "healthy scan must persist snapshot");

        let _ = std::fs::remove_dir_all(&cache);
    }

    /// 新 P1：待提交配置变更期间 flushSnapshot 绝不能把旧 store A 写成新配置 B 的 hash。
    /// 场景：A 快照已保存且有未落盘变化 → 配置切到 B（B 扫描全部根失败，旧 store A 被保留）
    /// → live config 为 B、store 仍为 A → flush 必须以 A 自己的 hash 落盘（或跳过），
    /// 下次冷启动才会按 B 过滤旧 A 范围内容；B 真正提交后再原子切换为 B 快照。
    #[test]
    fn flush_during_pending_config_change_never_pairs_old_store_with_new_config_hash() {
        use crate::file_kind::KIND_DOCUMENT;

        let root_a = scratch("pending_cfg_a");
        let root_b = scratch("pending_cfg_b");
        let cache = scratch("pending_cfg_cache");
        let old_file = root_a.join("old_rootA.txt");
        let new_file = root_b.join("new_rootB.txt");
        std::fs::write(&old_file, b"old").unwrap();
        std::fs::write(&new_file, b"new").unwrap();
        let a_str = root_a.to_string_lossy().into_owned();
        let b_str = root_b.to_string_lossy().into_owned();
        let missing_str = cache.join("missing_root").to_string_lossy().into_owned();
        let cache_str = cache.to_string_lossy().into_owned();
        let snap_file = cache.join(snapshot::SNAPSHOT_FILE);
        let manifest_file = cache.join(snapshot::MANIFEST_FILE);

        let hash_a = snapshot::config_hash(std::slice::from_ref(&a_str), &[], &[]);
        let hash_b_missing = snapshot::config_hash(std::slice::from_ref(&missing_str), &[], &[]);
        let hash_b = snapshot::config_hash(std::slice::from_ref(&b_str), &[], &[]);

        let engine = Arc::new(SearchEngine::new());
        {
            let mut cfg = engine.config.write();
            cfg.roots = vec![a_str.clone()];
            cfg.cache_dir = cache_str.clone();
        }
        // 手工提交一份「配置 A 的 store」，并带 A 的配置指纹（模拟 A 扫描已提交但尚未落盘）。
        let g = engine.index.begin_generation();
        let mut b = IndexBuilder::with_capacity(2);
        b.push_path(&old_file.to_string_lossy(), KIND_DOCUMENT, 3, 10);
        engine
            .index
            .commit_namespace_with_config(g, b.finish(), true, hash_a)
            .unwrap();
        engine.index.finish_calibration(g, true);
        assert_eq!(engine.index.store_config_hash(), hash_a);
        engine.flush_snapshot_sync();
        assert!(manifest_file.exists(), "A snapshot should be written under A hash");
        assert_eq!(engine.saved_config_hash.load(Ordering::Acquire), hash_a);

        // 保存之后又产生未落盘变化（例如校准/水合推进了 persist_version）。
        engine.index.bump_persist_version();

        // 切换到配置 B（不存在的根）：B 的扫描 all-roots-failed，旧 store A 被保留。
        engine
            .update_and_start_scan(vec![missing_str.clone()], vec![], vec![], None, false)
            .unwrap();
        let snap = wait_scan_settled(&engine, 5_000);
        assert!(snap.failed_count >= 1);
        assert!(engine.index.error_text().starts_with("all roots failed: "));
        assert_eq!(
            engine.index.store_config_hash(),
            hash_a,
            "store is still A while live config is B"
        );

        // 关键断言：此时后台 flush 不得把旧 store A 标成 B 的 hash。
        engine.flush_snapshot_sync();
        let cfg_b_missing = EngineConfig {
            roots: vec![missing_str.clone()],
            exclude_names: vec![],
            exclude_paths: vec![],
            cache_dir: cache_str.clone(),
        };
        let loaded_b = snapshot::load_filtered(&snap_file, hash_b_missing, |p| {
            entry_allowed_by_config(p, &cfg_b_missing)
        })
        .expect("snapshot should still exist");
        assert!(
            !loaded_b.config_matches,
            "old store A must never be persisted with pending config B's hash"
        );
        assert!(
            loaded_b
                .store
                .find_by_path(&old_file.to_string_lossy())
                .is_none(),
            "cold start with B must not restore in-scope-A files"
        );
        // 仍可用 A 的配置指纹恢复（说明写的是 A/A，而不是破坏快照或跳过全部）。
        let cfg_a = EngineConfig {
            roots: vec![a_str.clone()],
            exclude_names: vec![],
            exclude_paths: vec![],
            cache_dir: cache_str.clone(),
        };
        let loaded_a = snapshot::load_filtered(&snap_file, hash_a, |p| {
            entry_allowed_by_config(p, &cfg_a)
        })
        .expect("A snapshot should be present");
        assert!(loaded_a.config_matches, "A store must be saved under its own A hash");
        assert!(loaded_a
            .store
            .find_by_path(&old_file.to_string_lossy())
            .is_some());

        // 无新变化时重复 flush 不应再次改写（也不会以 live B 写盘）。
        engine.flush_snapshot_sync();
        let loaded_b_again = snapshot::load_filtered(&snap_file, hash_b_missing, |p| {
            entry_allowed_by_config(p, &cfg_b_missing)
        })
        .unwrap();
        assert!(!loaded_b_again.config_matches);

        // B 使用真实根并成功提交后：store 与 hash 原子切换为 B，flush 写出 B 快照。
        engine
            .update_and_start_scan(vec![b_str.clone()], vec![], vec![], None, true)
            .unwrap();
        wait_scan_settled(&engine, 5_000);
        assert_eq!(engine.index.store_config_hash(), hash_b);
        engine.flush_snapshot_sync();
        let cfg_b = EngineConfig {
            roots: vec![b_str.clone()],
            exclude_names: vec![],
            exclude_paths: vec![],
            cache_dir: cache_str,
        };
        let loaded_b_ok = snapshot::load_filtered(&snap_file, hash_b, |p| {
            entry_allowed_by_config(p, &cfg_b)
        })
        .expect("B snapshot should exist after B commits");
        assert!(
            loaded_b_ok.config_matches,
            "after B commits, snapshot must be saved under B hash"
        );
        assert!(
            loaded_b_ok
                .store
                .find_by_path(&old_file.to_string_lossy())
                .is_none(),
            "old root A files must not leak into B's snapshot"
        );
        assert!(loaded_b_ok
            .store
            .find_by_path(&new_file.to_string_lossy())
            .is_some());

        let _ = std::fs::remove_dir_all(&root_a);
        let _ = std::fs::remove_dir_all(&root_b);
        let _ = std::fs::remove_dir_all(&cache);
    }

    /// P2-05/P1-03/P2-07：水合目录 ENOENT 隐藏整棵子树、返回 notFound，并使 Treemap/narrow 缓存失效。
    #[test]
    fn hydrate_enoent_folder_hides_subtree_and_invalidates_treemap() {
        use crate::file_kind::{KIND_ALL, KIND_DOCUMENT, KIND_FOLDER};

        let engine = SearchEngine::new();
        {
            let mut cfg = engine.config.write();
            cfg.roots = vec!["/root".to_string()];
        }
        let g = engine.index.begin_generation();
        let mut b = IndexBuilder::with_capacity(4);
        b.push_path("/root/sub", KIND_FOLDER, 0, 10);
        b.push_path("/root/sub/a.pdf", KIND_DOCUMENT, 100, 10);
        b.push_path("/root/sub/deep", KIND_FOLDER, 0, 10);
        b.push_path("/root/sub/deep/b.pdf", KIND_DOCUMENT, 200, 10);
        engine.index.commit_namespace(g, b.finish(), true).unwrap();
        engine.index.finish_calibration(g, true);
        assert_eq!(engine.compute_treemap("", 800.0, 600.0, 3, Metric::Bytes).total_bytes, 300);
        let rev_before = engine.index.revision();

        let out = engine.hydrate_paths(&["/root/sub".to_string()]);
        assert_eq!(out.len(), 1);
        assert!(out[0].not_found, "folder ENOENT must set not_found");
        assert!(engine.overlay.read().is_removed("/root/sub"));
        assert!(engine.overlay.read().is_removed("/root/sub/a.pdf"));
        assert!(engine.overlay.read().is_removed("/root/sub/deep/b.pdf"));
        assert!(engine.index.revision() > rev_before, "hydrate ENOENT bumps revision");
        assert!(engine.treemap_cache.lock().is_none(), "treemap cache must be invalidated");
        assert!(engine.narrow_cache.lock().is_none());
        assert_eq!(
            engine.compute_treemap("", 800.0, 600.0, 3, Metric::Bytes).total_bytes,
            0,
            "treemap must not show removed-dir descendants"
        );
        let (res, _) = engine.search_with_mode(
            "pdf",
            KIND_ALL,
            10,
            SortSpec::new(SortField::Mtime, false),
            &[],
            SearchMode::Primary,
            0,
        );
        assert_eq!(res.total_matched, 0);
    }

    /// P1-02/P1-03/P1-04/P2-07（engine 级）：refreshDir 服从 roots/excludes，删除目录隐藏子孙，
    /// 重建同名目录只让新子项可见，并且 Treemap 同步反映（缓存失效）。
    #[test]
    fn refresh_dir_enforces_config_and_updates_search_and_treemap() {
        use crate::file_kind::{KIND_ALL, KIND_DOCUMENT, KIND_FOLDER};

        let root = scratch("refresh_cfg");
        let outside = scratch("refresh_outside");
        let sub = root.join("sub");
        std::fs::create_dir_all(sub.join("deep")).unwrap();
        std::fs::create_dir_all(root.join(".hidden")).unwrap();
        std::fs::create_dir_all(root.join("secret")).unwrap();
        let keep = root.join("keep.txt");
        let old = sub.join("old.pdf");
        let old_deep = sub.join("deep").join("old2.pdf");
        let hidden = root.join(".hidden").join("secret.txt");
        let secret = root.join("secret").join("private.txt");
        let outside_file = outside.join("out.txt");
        for (p, c) in [
            (&keep, b"k".as_slice()),
            (&old, b"o"),
            (&old_deep, b"o2"),
            (&hidden, b"h"),
            (&secret, b"s"),
            (&outside_file, b"x"),
        ] {
            std::fs::write(p, c).unwrap();
        }
        let root_str = root.to_string_lossy().into_owned();
        let outside_str = outside.to_string_lossy().into_owned();
        let sub_str = sub.to_string_lossy().into_owned();

        let engine = Arc::new(SearchEngine::new());
        {
            let mut cfg = engine.config.write();
            cfg.roots = vec![root_str.clone()];
            cfg.exclude_names = vec!["secret".to_string()];
            cfg.exclude_paths = vec![root.join("secret").to_string_lossy().into_owned()];
        }
        let g = engine.index.begin_generation();
        let mut b = IndexBuilder::with_capacity(8);
        b.push_path(&keep.to_string_lossy(), KIND_DOCUMENT, 1, 10);
        b.push_path(&sub_str, KIND_FOLDER, 0, 10);
        b.push_path(&old.to_string_lossy(), KIND_DOCUMENT, 1, 10);
        b.push_path(&old_deep.to_string_lossy(), KIND_DOCUMENT, 2, 10);
        // 旧索引里即使曾包含隐藏/被排除项，refreshDir 也必须按当前配置将其隐藏。
        b.push_path(&root.join(".hidden").to_string_lossy(), KIND_FOLDER, 0, 10);
        b.push_path(&hidden.to_string_lossy(), KIND_DOCUMENT, 1, 10);
        b.push_path(&root.join("secret").to_string_lossy(), KIND_FOLDER, 0, 10);
        b.push_path(&secret.to_string_lossy(), KIND_DOCUMENT, 1, 10);
        engine.index.commit_namespace(g, b.finish(), true).unwrap();
        engine.index.finish_calibration(g, true);

        // 任意 outside-root refreshDir 必须被拒绝且不产生任何变更。
        let seq_before = engine.overlay.read().seq();
        assert!(!engine.refresh_dir(&outside_str));
        assert_eq!(engine.overlay.read().seq(), seq_before);

        // 磁盘：删除整个 sub 目录，新增一个允许的 txt 与一个隐藏文件。
        std::fs::remove_dir_all(&sub).unwrap();
        let added = root.join("added.txt");
        std::fs::write(&added, b"new").unwrap();
        std::fs::write(root.join(".new_hidden"), b"h").unwrap();
        assert!(engine.refresh_dir(&root_str));

        assert!(engine.overlay.read().is_removed(&sub_str));
        assert!(engine.overlay.read().is_removed(&old.to_string_lossy()));
        assert!(engine.overlay.read().is_removed(&old_deep.to_string_lossy()));
        assert!(engine.overlay.read().is_removed(&hidden.to_string_lossy()));
        assert!(engine.overlay.read().is_removed(&secret.to_string_lossy()));
        let added_overlay: Vec<String> = engine
            .overlay
            .read()
            .added_entries()
            .map(|e| e.path.clone())
            .collect();
        assert!(added_overlay.iter().any(|p| p.ends_with("added.txt")));
        assert!(!added_overlay.iter().any(|p| p.contains(".hidden") || p.ends_with(".new_hidden")));
        assert!(!added_overlay.iter().any(|p| p.ends_with("secret.txt") || p.ends_with("private.txt")));

        let (pdfs, _) = engine.search_with_mode(
            "pdf",
            KIND_ALL,
            10,
            SortSpec::new(SortField::Mtime, false),
            &[],
            SearchMode::Primary,
            0,
        );
        assert_eq!(pdfs.total_matched, 0, "removed dir descendants must be hidden");
        let (added_hits, _) = engine.search_with_mode(
            "added",
            KIND_ALL,
            10,
            SortSpec::new(SortField::Mtime, false),
            &[],
            SearchMode::Primary,
            0,
        );
        assert_eq!(added_hits.total_matched, 1);

        let tm = engine.compute_treemap("", 800.0, 600.0, 3, Metric::Bytes);
        assert_eq!(tm.total_bytes, 1 + 3, "keep.txt(1) + added.txt(3), removed sub excluded");
        assert_eq!(tm.total_files, 2);
        assert!(tm.tiles.iter().any(|t| t.path.ends_with("added.txt")));
        assert!(!tm.tiles.iter().any(|t| t.path.contains("old") || t.path.contains("sub")));

        // 重建同名目录 + 新子项：旧子孙保持隐藏，新子项可见。
        std::fs::create_dir_all(&sub).unwrap();
        let fresh = sub.join("fresh.pdf");
        std::fs::write(&fresh, b"fresh").unwrap();
        // 先刷新父目录：重建的目录自身恢复可见，但旧子孙仍由 tombstone 隐藏。
        assert!(engine.refresh_dir(&root_str));
        assert!(!engine.overlay.read().is_removed(&sub_str));
        assert!(engine.overlay.read().is_removed(&old.to_string_lossy()));
        // 再对子目录做浅刷新：新子项精确 added，旧子孙继续保持隐藏。
        assert!(engine.refresh_dir(&sub_str));
        assert!(!engine.overlay.read().is_removed(&fresh.to_string_lossy()));
        assert!(engine.overlay.read().is_removed(&old.to_string_lossy()));
        let (pdfs, _) = engine.search_with_mode(
            "pdf",
            KIND_ALL,
            10,
            SortSpec::new(SortField::Mtime, false),
            &[],
            SearchMode::Primary,
            0,
        );
        assert_eq!(pdfs.total_matched, 1, "only fresh.pdf should be visible");
        assert!(pdfs.hits[0].path.ends_with("fresh.pdf"));
        let tm2 = engine.compute_treemap("", 800.0, 600.0, 3, Metric::Bytes);
        assert_eq!(tm2.total_files, 3);
        assert!(tm2.tiles.iter().any(|t| t.path.ends_with("fresh.pdf")));

        let _ = std::fs::remove_dir_all(&root);
        let _ = std::fs::remove_dir_all(&outside);
    }

    /// P2-02：主窗与快搜使用独立取消泳道，互不取消；同泳道更大序号才取消旧请求。
    #[test]
    fn search_cancellation_lanes_are_independent() {
        use crate::file_kind::{KIND_ALL, KIND_DOCUMENT};

        let engine = SearchEngine::new();
        let g = engine.index.begin_generation();
        let mut b = IndexBuilder::with_capacity(2);
        b.push_path("/a/report.pdf", KIND_DOCUMENT, 10, 10);
        engine.index.commit_namespace(g, b.finish(), true).unwrap();
        engine.index.finish_calibration(g, true);
        let spec = SortSpec::new(SortField::Mtime, false);

        // 快搜推进自己的水位（lane=1）不应取消主窗（lane=0）的 seq=5。
        engine.bump_search_seq(1, 10);
        let (r, _) = engine.search_with_seq_lane(
            "report",
            KIND_ALL,
            10,
            spec,
            &[],
            SearchMode::Primary,
            0,
            Some(5),
            0,
        );
        assert!(!r.cancelled, "quick search must not cancel main window search");
        assert_eq!(r.total_matched, 1);

        // 主窗自己推进到 seq=6 后，旧 seq=5 才被取消；快搜 seq=10 不受影响。
        engine.bump_search_seq(0, 6);
        let (r_main_old, _) = engine.search_with_seq_lane(
            "report",
            KIND_ALL,
            10,
            spec,
            &[],
            SearchMode::Primary,
            0,
            Some(5),
            0,
        );
        assert!(r_main_old.cancelled);
        let (r_quick, _) = engine.search_with_seq_lane(
            "report",
            KIND_ALL,
            10,
            spec,
            &[],
            SearchMode::Primary,
            0,
            Some(10),
            1,
        );
        assert!(!r_quick.cancelled, "main window bump must not cancel quick search");

        // 快搜自己下一次请求（seq=11）取消旧的 seq=10。
        engine.bump_search_seq(1, 11);
        let (r_quick_old, _) = engine.search_with_seq_lane(
            "report",
            KIND_ALL,
            10,
            spec,
            &[],
            SearchMode::Primary,
            0,
            Some(10),
            1,
        );
        assert!(r_quick_old.cancelled);
    }

    /// P3-13 + P1-06：快照恢复过滤只检查相对匹配 root 的路径段；
    /// 排除祖先段名（如 `Users`）不得过滤掉全部条目；显式回选的嵌套 root 不受祖先 excludePath 影响。
    #[test]
    fn snapshot_config_filter_uses_relative_segments_and_explicit_roots() {
        let cfg = |roots: &[&str], names: &[&str], paths: &[&str]| EngineConfig {
            roots: roots.iter().map(|s| s.to_string()).collect(),
            exclude_names: names.iter().map(|s| s.to_string()).collect(),
            exclude_paths: paths.iter().map(|s| s.to_string()).collect(),
            cache_dir: String::new(),
        };

        // 排除 `Users`（root 的祖先段）：其下所有条目仍应允许。
        let c = cfg(&["/storage/Users/currentUser/Documents"], &["Users"], &[]);
        assert!(entry_allowed_by_config(
            "/storage/Users/currentUser/Documents/a.txt",
            &c
        ));
        // 但 root 之下名为 Users 的目录仍被排除。
        let c2 = cfg(&["/storage/root"], &["Users"], &[]);
        assert!(!entry_allowed_by_config("/storage/root/Users/a.txt", &c2));
        assert!(entry_allowed_by_config("/storage/root/other/a.txt", &c2));

        // 显式回选的嵌套 root `/u/docs/a` 必须保留，即使 `/u` 的 excludePaths 有 `/u/docs`。
        let c3 = cfg(&["/u", "/u/docs/a"], &[], &["/u/docs"]);
        assert!(entry_allowed_by_config("/u/docs/a/keep.txt", &c3), "explicit nested root wins");
        assert!(!entry_allowed_by_config("/u/docs/b/skip.txt", &c3), "excluded sibling stays out");
        assert!(entry_allowed_by_config("/u/top.txt", &c3));
        // 仅配置 `/u` 时 `/u/docs` 下全部排除。
        let c4 = cfg(&["/u"], &[], &["/u/docs"]);
        assert!(!entry_allowed_by_config("/u/docs/a/keep.txt", &c4));

        // P3：excludeNames 只作用于目录段，不得按文件 basename 过滤（与扫描器一致）；
        // 但作为中间目录段的同名路径仍被排除。
        let c5 = cfg(&["/storage/root"], &["secret"], &[]);
        assert!(entry_allowed_by_config("/storage/root/secret", &c5), "file basename 'secret' must be allowed");
        assert!(entry_allowed_by_config("/storage/root/keep/secret", &c5));
        assert!(!entry_allowed_by_config("/storage/root/secret/a.txt", &c5), "dir segment 'secret' still excluded");
        assert!(!entry_allowed_by_config("/storage/root/keep/secret/a.txt", &c5));
    }

    /// P2-1：内存索引已空（cur_ver==0、store 为空）时，显式空范围扫描仍必须清理磁盘上旧快照。
    #[test]
    fn empty_scope_removes_preexisting_snapshot_even_when_index_empty() {
        use crate::file_kind::{KIND_DOCUMENT, KIND_FOLDER};

        let cache = scratch("empty_scope_preexisting_cache");
        let root = scratch("empty_scope_preexisting_root");
        let root_str = root.to_string_lossy().into_owned();
        let file = root.join("old.txt");
        std::fs::write(&file, b"old").unwrap();
        let mut b = IndexBuilder::with_capacity(3);
        b.push_path(&root_str, KIND_FOLDER, 0, 10);
        b.push_path(&file.to_string_lossy(), KIND_DOCUMENT, 3, 10);
        let store = b.finish();
        let hash_a = snapshot::config_hash(std::slice::from_ref(&root_str), &[], &[]);

        let cache_str = cache.to_string_lossy().into_owned();
        let snap_file = cache.join(snapshot::SNAPSHOT_FILE);
        let manifest = cache.join(snapshot::MANIFEST_FILE);
        snapshot::save_v4_ro_and_meta(&snap_file, &store, hash_a, 1_700_000_000_000).unwrap();
        assert!(manifest.exists(), "pre-existing snapshot fixture must exist");
        let ro_before = std::fs::read_dir(&cache)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| {
                let n = e.file_name().to_string_lossy().into_owned();
                n.starts_with("index.v4.") && n.ends_with(".ro")
            })
            .count();
        assert!(ro_before >= 1);

        // 全新引擎：内存 store 为空、persist_version == 0、saved_config_hash == 0。
        let engine = Arc::new(SearchEngine::new());
        assert!(engine.index.is_empty());
        assert_eq!(engine.index.persist_version(), 0);
        engine
            .update_and_start_scan(vec![], vec![], vec![], Some(cache_str), false)
            .unwrap();
        let empty_hash = snapshot::config_hash(&[], &[], &[]);
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(3);
        while std::time::Instant::now() < deadline {
            if !manifest.exists()
                && engine.saved_config_hash.load(Ordering::Acquire) == empty_hash
            {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        assert!(
            !manifest.exists(),
            "explicit empty scope must remove pre-existing manifest even with empty in-memory index"
        );
        assert!(snapshot::load_filtered(&snap_file, hash_a, |_| true).is_none());
        let remaining: Vec<String> = std::fs::read_dir(&cache)
            .unwrap()
            .filter_map(|e| e.ok())
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .filter(|n| n.starts_with("index.v4."))
            .collect();
        assert!(remaining.is_empty(), "stale snapshot files must be cleaned: {remaining:?}");

        let _ = std::fs::remove_dir_all(&root);
        let _ = std::fs::remove_dir_all(&cache);
    }

    /// P2-2：refreshDir 从策略构造到 Overlay 写入完成必须持有 config 读锁；
    /// 否则并发 updateScanRoots(B) 可插入，让 A 策略写入的 overlay 条目获得比 B 扫描起点更大的 seq。
    #[test]
    fn refresh_dir_holds_config_read_lock_across_policy_and_overlay_write() {
        let root = scratch("refresh_toc_tou");
        let root_str = root.to_string_lossy().into_owned();
        std::fs::write(root.join("new.txt"), b"hello").unwrap();
        let engine = Arc::new(SearchEngine::new());
        {
            let mut cfg = engine.config.write();
            cfg.roots = vec![root_str.clone()];
        }
        let writer_done = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let handles: Arc<Mutex<Vec<std::thread::JoinHandle<()>>>> =
            Arc::new(Mutex::new(Vec::new()));
        let writer_engine = Arc::clone(&engine);
        let wd = Arc::clone(&writer_done);
        let hs = Arc::clone(&handles);
        *engine.refresh_policy_hook.lock() = Some(Arc::new(move || {
            let e = Arc::clone(&writer_engine);
            let wd_inner = Arc::clone(&wd);
            let hs = Arc::clone(&hs);
            let h = std::thread::spawn(move || {
                e.config.write().roots = vec!["/other_root".to_string()];
                wd_inner.store(true, Ordering::SeqCst);
            });
            std::thread::sleep(std::time::Duration::from_millis(40));
            assert!(
                !wd.load(Ordering::SeqCst),
                "updateScanRoots must stay blocked until refreshDir finishes policy check + overlay write"
            );
            hs.lock().push(h);
        }));

        assert!(engine.refresh_dir(&root_str));
        let handles_left: Vec<_> = handles.lock().drain(..).collect();
        for h in handles_left {
            h.join().unwrap();
        }
        *engine.refresh_policy_hook.lock() = None;
        assert!(writer_done.load(Ordering::SeqCst), "config writer must complete after refresh returns");
        assert_eq!(engine.config.read().roots, vec!["/other_root".to_string()]);
        assert!(engine
            .overlay
            .read()
            .added_entries()
            .any(|e| e.path.ends_with("new.txt")));

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn trim_memory_clears_runtime_caches_and_preserves_search() {
        use crate::file_kind::{KIND_ALL, KIND_DOCUMENT};
        use crate::model::IndexBuilder;
        use crate::query::{SortField, SortSpec};
        use crate::query_parser::SearchMode;
        use crate::treemap::Metric;

        let engine = SearchEngine::new();
        engine.config.write().roots = vec!["/root".to_string()];
        let gen = engine.index.begin_generation();
        let mut b = IndexBuilder::with_capacity(4);
        b.push_path("/root/alpha.txt", KIND_DOCUMENT, 128, 1_700_000_000);
        b.push_path("/root/beta.txt", KIND_DOCUMENT, 256, 1_700_000_001);
        engine.index.commit_namespace(gen, b.finish(), true).unwrap();
        engine.index.finish_calibration(gen, true);

        let (before, _) = engine.search_with_mode(
            "alpha",
            KIND_ALL,
            10,
            SortSpec::new(SortField::Mtime, false),
            &[],
            SearchMode::Primary,
            0,
        );
        assert_eq!(before.total_matched, 1);
        assert!(engine.narrow_cache.lock().is_some());

        let tm_before = engine.compute_treemap("", 800.0, 600.0, 3, Metric::Bytes);
        assert_eq!(tm_before.total_files, 2);
        assert!(engine.treemap_cache.lock().is_some());

        engine.trim_memory();
        assert!(engine.narrow_cache.lock().is_none(), "trim_memory must clear narrow_cache");
        assert!(engine.treemap_cache.lock().is_none(), "trim_memory must clear treemap_cache");

        // 清理缓存后，再次搜索与 Treemap 必须透明重建并返回一致结果。
        let (after, _) = engine.search_with_mode(
            "alpha",
            KIND_ALL,
            10,
            SortSpec::new(SortField::Mtime, false),
            &[],
            SearchMode::Primary,
            0,
        );
        assert_eq!(after.total_matched, 1);
        assert_eq!(after.hits[0].path, "/root/alpha.txt");
        let tm_after = engine.compute_treemap("", 800.0, 600.0, 3, Metric::Bytes);
        assert_eq!(tm_after.total_files, 2);
        assert_eq!(tm_after.total_bytes, tm_before.total_bytes);
    }

    #[test]
    fn v5_calibration_swaps_to_mmap_meta_hydrates_and_persists_dir_metas() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("target/test-tmp")
            .join(format!("v5_e2e_{}", std::process::id()));
        let cache = root.join("cache");
        let docs = root.join("docs");
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&cache).unwrap();
        std::fs::create_dir_all(&docs).unwrap();
        let f1 = docs.join("alpha.txt");
        std::fs::write(&f1, b"hello").unwrap();

        let engine = Arc::new(SearchEngine::new());
        let docs_str = docs.to_string_lossy().into_owned();
        let cache_str = cache.to_string_lossy().into_owned();
        engine
            .update_and_start_scan(vec![docs_str.clone()], vec![], vec![], Some(cache_str.clone()), true)
            .unwrap();
        // 等待扫描与阶段二校准完成
        for _ in 0..200 {
            let st = engine.index.snapshot();
            if !st.scanning && !st.calibrating && st.count >= 1 {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(15));
        }
        engine.flush_snapshot_sync();

        let st1 = engine.index.current_store();
        assert!(st1.is_mapped(), ".ro must be mmapped after flush");
        assert!(st1.is_meta_mapped(), ".meta must be mmapped after calibration flush");
        assert!(!st1.has_dir_metas(), "dir_metas heap must be released after flush");
        assert_eq!(st1.approx_heap_bytes(), 0, "resident anonymous heap must drop to 0");
        let ro_id = st1.ro_id();
        let snap_path = cache.join(snapshot::SNAPSHOT_FILE);
        let dms_before = snapshot::load_dir_metas(&snap_path, ro_id, st1.dir_count())
            .expect("dir_metas must be readable from disk .meta");
        assert!(dms_before.iter().any(|&(m, _)| m != 0));
        drop(st1);

        // 在 Mapped 态下通过水合路径写入新元数据（覆盖热补丁层）
        std::fs::write(&f1, b"hello world 12345").unwrap();
        let idx = engine
            .index
            .current_store()
            .find_by_path(&f1.to_string_lossy())
            .unwrap();
        let next_gen = engine.index.generation() + 1;
        engine
            .index
            .current_store()
            .metas
            .store(idx, 17, 1_700_005_000, next_gen);
        assert!(engine.index.current_store().metas.has_patches());
        assert_eq!(engine.index.current_store().metas.load(idx), (17, 1_700_005_000));

        // 再次 flushSnapshot：合并补丁落盘、清理旧 .meta、透传原有 dir_metas
        engine.flush_snapshot_sync();
        let st2 = engine.index.current_store();
        assert!(st2.is_meta_mapped());
        assert!(!st2.metas.has_patches(), "patches must be merged into new mapped .meta");
        assert_eq!(st2.metas.load(idx), (17, 1_700_005_000));
        let dms_after = snapshot::load_dir_metas(&snap_path, st2.ro_id(), st2.dir_count())
            .expect("dir_metas must survive patch-merge rewrite");
        assert_eq!(dms_after, dms_before);
        drop(st2);

        // 发起增量重扫（dir_metas 已从内存释放，需按需从磁盘读回）
        engine
            .update_and_start_scan(vec![docs_str], vec![], vec![], Some(cache_str), false)
            .unwrap();
        for _ in 0..200 {
            let st = engine.index.snapshot();
            if !st.scanning && !st.calibrating {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(15));
        }
        let st3 = engine.index.current_store();
        let idx3 = st3.find_by_path(&f1.to_string_lossy()).unwrap();
        assert_eq!(st3.metas.load(idx3).0, 17);

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn v6_zero_copy_probe_unchanged_small_patch_and_nested_dir() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos());
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("target/test-tmp")
            .join(format!("v6_probe_{}_{}", std::process::id(), nanos));
        let docs = root.join("docs");
        let cache = root.join("cache");
        std::fs::create_dir_all(&docs).unwrap();
        std::fs::create_dir_all(&cache).unwrap();
        let f1 = docs.join("初始报告.txt");
        std::fs::write(&f1, b"init").unwrap();

        let docs_str = docs.to_string_lossy().to_string();
        let cache_str = cache.to_string_lossy().to_string();

        // 1. 首次全量扫描 + 落盘，随后用新引擎冷恢复快照（触发 prune_baseline_hash + config_matches_snapshot）。
        {
            let e0 = Arc::new(SearchEngine::new());
            e0.update_and_start_scan(vec![docs_str.clone()], vec![], vec![], Some(cache_str.clone()), true)
                .unwrap();
            for _ in 0..200 {
                let st = e0.index.snapshot();
                if !st.scanning && !st.calibrating {
                    break;
                }
                std::thread::sleep(std::time::Duration::from_millis(15));
            }
            e0.flush_snapshot_sync();
        }
        // 等待超过 racy-git 2s 保护窗，使目录时间戳稳定可剪枝。
        std::thread::sleep(std::time::Duration::from_secs(3));

        let engine = Arc::new(SearchEngine::new());
        // 首次冷恢复 + 增量（0 变动走零拷贝探针短路）
        engine
            .update_and_start_scan(vec![docs_str.clone()], vec![], vec![], Some(cache_str.clone()), false)
            .unwrap();
        for _ in 0..200 {
            let st = engine.index.snapshot();
            if !st.scanning && !st.calibrating {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(15));
        }
        let store_ptr_1 = Arc::as_ptr(&engine.index.current_store()) as usize;
        let rev_1 = engine.index.snapshot().revision;
        assert!(
            !engine.index.current_store().has_dir_metas(),
            "zero-copy probe must release cold-start dir_metas heap"
        );

        // 2. 小变动：在 docs 新增 1 文件 + 新建嵌套子目录 newsub/deep.pdf
        let f2 = docs.join("新增合同.pdf");
        let nested = docs.join("newsub");
        std::fs::create_dir_all(&nested).unwrap();
        let f3 = nested.join("deep.pdf");
        std::fs::write(&f2, b"contract").unwrap();
        std::fs::write(&f3, b"deep").unwrap();

        engine
            .update_and_start_scan(vec![docs_str.clone()], vec![], vec![], Some(cache_str.clone()), false)
            .unwrap();
        for _ in 0..200 {
            let st = engine.index.snapshot();
            if !st.scanning && !st.calibrating {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(15));
        }
        let store_ptr_2 = Arc::as_ptr(&engine.index.current_store()) as usize;
        let rev_2 = engine.index.snapshot().revision;
        assert_eq!(store_ptr_2, store_ptr_1, "small diff must patch via Overlay without rebuilding store");
        assert!(rev_2 > rev_1, "small diff must bump revision");

        let (r_new, _) = engine.search("xinzeng", crate::file_kind::KIND_ALL, 10, SortSpec::new(crate::query::SortField::Name, true), &[]);
        assert_eq!(r_new.total_matched, 1, "pinyin search must find Overlay-patched file");
        let (r_deep, _) = engine.search("deep", crate::file_kind::KIND_ALL, 10, SortSpec::new(crate::query::SortField::Name, true), &[]);
        assert_eq!(r_deep.total_matched, 1, "nested new subdir file must be discovered by probe");

        // 3. 再次 0 变动增量：probe_dir_metas 记住已补丁目录的新时间戳，不重复推进 revision。
        engine
            .update_and_start_scan(vec![docs_str.clone()], vec![], vec![], Some(cache_str.clone()), false)
            .unwrap();
        for _ in 0..200 {
            let st = engine.index.snapshot();
            if !st.scanning && !st.calibrating {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(15));
        }
        assert_eq!(engine.index.snapshot().revision, rev_2, "second unchanged probe must not re-detect patched dirs");

        // 4. 删除嵌套目录 newsub：增量探针隐藏其子树。
        std::fs::remove_dir_all(&nested).unwrap();
        engine
            .update_and_start_scan(vec![docs_str], vec![], vec![], Some(cache_str), false)
            .unwrap();
        for _ in 0..200 {
            let st = engine.index.snapshot();
            if !st.scanning && !st.calibrating {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(15));
        }
        let (r_gone, _) = engine.search("deep", crate::file_kind::KIND_ALL, 10, SortSpec::new(crate::query::SortField::Name, true), &[]);
        assert_eq!(r_gone.total_matched, 0, "deleted nested subdir must be hidden after probe");

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn v6_trim_mmap_pages_preserves_narrow_and_treemap_caches() {
        let engine = Arc::new(SearchEngine::new());
        let mut builder = crate::model::IndexBuilder::with_capacity(8);
        builder.push_path("/docs/年度报告.pdf", crate::file_kind::KIND_DOCUMENT, 4096, 1_700_000_000);
        builder.push_path("/docs/季度报告.docx", crate::file_kind::KIND_DOCUMENT, 8192, 1_700_000_100);
        let store = builder.finish();
        {
            let mut cfg = engine.config.write();
            cfg.roots = vec!["/docs".to_string()];
        }
        let gen = engine.index.begin_generation();
        let _ = engine.index.commit_namespace(gen, store, true);
        let _ = engine.index.finish_calibration(gen, false);

        // 填充 narrow_cache 与 treemap_cache
        let (r1, _) = engine.search("baogao", crate::file_kind::KIND_ALL, 10, SortSpec::new(crate::query::SortField::Mtime, false), &[]);
        assert_eq!(r1.total_matched, 2);
        let _ = engine.compute_treemap("", 800.0, 600.0, 3, Metric::Bytes);
        assert!(engine.narrow_cache.lock().is_some());
        assert!(engine.treemap_cache.lock().is_some());

        // 前台轻回收 trim_mmap_pages：必须保留 narrow_cache 与 treemap_cache，且单列 load_size/load_mtime 与搜索均正常。
        engine.trim_mmap_pages();
        assert!(engine.narrow_cache.lock().is_some(), "trim_mmap_pages must preserve narrow_cache");
        assert!(engine.treemap_cache.lock().is_some(), "trim_mmap_pages must preserve treemap_cache");

        let (r2, _) = engine.search("baogao", crate::file_kind::KIND_ALL, 10, SortSpec::new(crate::query::SortField::Mtime, false), &[]);
        assert_eq!(r2.total_matched, 2);
        assert_eq!(r2.hits[0].name, "季度报告.docx");
        assert_eq!(r2.hits[0].size, 8192);
        assert_eq!(r2.hits[0].mtime, 1_700_000_100);
    }
}
