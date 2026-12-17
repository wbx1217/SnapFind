use crate::frecency::{FrecencyStore, FRECENCY_FILE};
use crate::hydrate::Hydrated;
use crate::index::{FileIndex, IndexSnapshot};
use crate::model::IndexStore;
use crate::overlay::Overlay;
use crate::query::{QueryResult, SearchOptions, SortField, SortSpec};
use crate::query_parser::SearchMode;
use crate::rank::RankContext;
use crate::scanner::{ScanJob, ScanMode};
use crate::snapshot;
use crate::treemap::{self, Metric, TreemapCache, TreemapResult};
use parking_lot::{Mutex, RwLock};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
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
    frecency: Mutex<FrecencyStore>,
    frecency_path: RwLock<Option<PathBuf>>,
    frecency_save_seq: AtomicU64,
    overlay: RwLock<Overlay>,
    latest_search_seq: AtomicU64,
    narrow_cache: Mutex<Option<NarrowCacheEntry>>,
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
            frecency: Mutex::new(FrecencyStore::default()),
            frecency_path: RwLock::new(None),
            frecency_save_seq: AtomicU64::new(0),
            overlay: RwLock::new(Overlay::new()),
            latest_search_seq: AtomicU64::new(0),
            narrow_cache: Mutex::new(None),
        }
    }

    pub fn set_frecency_dir(&self, files_dir: &str) {
        if files_dir.is_empty() {
            return;
        }
        let path = std::path::Path::new(files_dir).join(FRECENCY_FILE);
        let now_sec = Self::now_ms() / 1000;
        let loaded = FrecencyStore::load_file(&path, now_sec);
        {
            let mut guard = self.frecency.lock();
            if guard.len() == 0 {
                *guard = loaded;
            }
        }
        *self.frecency_path.write() = Some(path);
    }

    pub fn record_visit(self: &Arc<Self>, path: &str, is_dir: bool) {
        let now_sec = Self::now_ms() / 1000;
        let changed = self.frecency.lock().record(path, is_dir, now_sec);
        if changed {
            self.schedule_frecency_save();
        }
    }

    pub fn set_frecency_enabled(self: &Arc<Self>, enabled: bool) {
        let mut guard = self.frecency.lock();
        if guard.is_enabled() == enabled {
            return;
        }
        guard.set_enabled(enabled);
        drop(guard);
        self.schedule_frecency_save();
    }

    pub fn clear_frecency(self: &Arc<Self>) {
        self.frecency.lock().clear();
        self.schedule_frecency_save();
    }

    fn schedule_frecency_save(self: &Arc<Self>) {
        if self.frecency_path.read().is_none() {
            return;
        }
        let seq = self.frecency_save_seq.fetch_add(1, Ordering::AcqRel) + 1;
        let me = Arc::clone(self);
        let _ = std::thread::Builder::new()
            .name("filesearch-frecency".to_string())
            .spawn(move || {
                std::thread::sleep(std::time::Duration::from_secs(2));
                if me.frecency_save_seq.load(Ordering::Acquire) != seq {
                    return;
                }
                me.flush_frecency_sync();
            });
    }

    pub fn flush_frecency_sync(&self) {
        let Some(path) = self.frecency_path.read().clone() else {
            return;
        };
        let snapshot = self.frecency.lock().clone();
        if let Err(err) = snapshot.save_file(&path) {
            crate::log_warn!("frecency save failed: {err}");
        }
    }

    pub fn status(&self) -> (IndexSnapshot, Vec<String>) {
        let roots = self.config.read().roots.clone();
        (self.index.snapshot(), roots)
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
        let (cfg, config_changed) = {
            let mut cfg = self.config.write();
            let changed = !self.index.is_empty()
                && (cfg.roots != roots
                    || cfg.exclude_names != exclude_names
                    || cfg.exclude_paths != exclude_paths);
            cfg.roots = roots;
            cfg.exclude_names = exclude_names;
            cfg.exclude_paths = exclude_paths;
            if let Some(dir) = cache_dir {
                cfg.cache_dir = dir;
            }
            (cfg.clone(), changed)
        };
        self.start_scan_with_config(cfg, force_full || config_changed)
    }

    fn start_scan_with_config(
        self: &Arc<Self>,
        cfg: EngineConfig,
        force_full: bool,
    ) -> Result<(), String> {
        if self.index.is_empty() {
            self.restore_snapshot(&cfg);
        }

        let overlay_seq_at_start = self.overlay.read().seq();
        let gen = self.index.begin_generation();
        let mode = if force_full {
            ScanMode::Full
        } else {
            ScanMode::Incremental
        };
        let job = ScanJob::new(
            cfg.roots,
            cfg.exclude_names,
            cfg.exclude_paths,
            Arc::clone(&self.index),
            gen,
        )
        .with_mode(mode);
        // 阶段 1 命名空间完成立刻裁剪扫描前旧 Overlay 并落一次盘；
        // 阶段 2 元数据校准完成再补落一次盘（force=true，确保真实 mtime/size 持久化）。
        let me_ns = Arc::clone(self);
        let me_cal = Arc::clone(self);
        let job = job.with_callbacks(
            Box::new(move || {
                me_ns.overlay.write().prune_before(overlay_seq_at_start);
                me_ns.save_snapshot(false);
            }),
            Box::new(move || me_cal.save_snapshot(true)),
        );
        if let Err(err) = job.spawn() {
            self.index.abort_generation(gen);
            return Err(format!("failed to spawn scanner thread: {}", err.kind()));
        }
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
            return;
        }
        if self.index.restore(loaded.store) {
            if loaded.config_matches {
                self.saved_config_hash.store(hash, Ordering::Release);
                self.saved_persist_version
                    .store(self.index.persist_version(), Ordering::Release);
            }
            crate::log_info!(
                "snapshot restored {} entries in {}ms (config_match={})",
                count,
                started.elapsed().as_millis(),
                loaded.config_matches
            );
        }
    }

    /// 检查自上次成功落盘以来索引数据或配置是否发生过变化。
    fn has_unsaved_changes(&self, cfg: &EngineConfig) -> bool {
        let cur_ver = self.index.persist_version();
        // 从未建过索引且未落过盘（例如未授权态切后台），无需创建空快照。
        if cur_ver == 0 && self.index.is_empty() && self.saved_config_hash.load(Ordering::Acquire) == 0 {
            return false;
        }
        let hash = snapshot::config_hash(&cfg.roots, &cfg.exclude_names, &cfg.exclude_paths);
        cur_ver != self.saved_persist_version.load(Ordering::Acquire)
            || hash != self.saved_config_hash.load(Ordering::Acquire)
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
        let cfg = self.config.read().clone();
        let Some(path) = Self::snapshot_path_from(&cfg.cache_dir) else {
            return;
        };
        if !self.has_unsaved_changes(&cfg) {
            return;
        }
        // 在取 store 之前先采样版本号：保存期间并发发生的校准写入会使 persist_version > snap_ver，
        // 保证后续落盘不会被误跳过。
        let snap_ver = self.index.persist_version();
        let store = self.index.current_store();
        let hash = snapshot::config_hash(&cfg.roots, &cfg.exclude_names, &cfg.exclude_paths);
        let started = std::time::Instant::now();
        match snapshot::save_v4_ro_and_meta(&path, &store, hash, now as i64) {
            Ok(maybe_mapped) => {
                self.saved_persist_version
                    .fetch_max(snap_ver, Ordering::AcqRel);
                self.saved_config_hash.store(hash, Ordering::Release);
                if let Some(mapped) = maybe_mapped {
                    let new_ro_id = mapped.ro_id();
                    let guard_ref = mapped.mmap_guard_cloned();
                    let swapped = self.index.swap_mapped_store(&store.metas, mapped);
                    if swapped {
                        snapshot::cleanup_stale_files(&path, new_ro_id);
                    } else if let Some(g) = guard_ref {
                        // 落盘期间已有更新一代提交：标记本次过期的 .ro 文件在释放后自动清理
                        g.mark_delete_on_drop();
                    }
                    crate::log_info!(
                        "snapshot v4 saved {} entries in {}ms (mapped_swap={})",
                        store.len(),
                        started.elapsed().as_millis(),
                        swapped
                    );
                } else {
                    crate::log_info!(
                        "snapshot v4 meta saved {} entries in {}ms",
                        store.len(),
                        started.elapsed().as_millis()
                    );
                }
            }
            Err(err) => crate::log_warn!("snapshot save failed: kind={:?}", err.kind()),
        }
    }

    /// 退后台/托盘闲置时通知内核回收只读 `mmap` 干净页，压低常驻 RSS。
    pub fn trim_memory(&self) {
        self.index.current_store().trim_memory();
    }

    /// 异步落盘（供扫描线程回调使用），通过 `snapshot_io_lock` + `snapshot_seq` 保证顺序不倒挂。
    pub fn save_snapshot(self: &Arc<Self>, force: bool) {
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
        self.flush_frecency_sync();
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

    pub fn bump_search_seq(&self, seq: u64) {
        self.latest_search_seq.fetch_max(seq, Ordering::AcqRel);
    }

    pub fn refresh_dir(&self, dir_path: &str) -> bool {
        let store = self.index.current_store();
        let changed = self.overlay.write().refresh_dir(dir_path, &store);
        if changed {
            *self.treemap_cache.lock() = None;
            *self.narrow_cache.lock() = None;
            self.index.bump_revision();
        }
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
        let (store, gen, snap) = self.index.store_with_snapshot();
        let now_sec = (Self::now_ms() / 1000) as i64;
        let ctx = if (spec.field == SortField::Relevance || mode == SearchMode::SimilarOnly)
            && !query.trim().is_empty()
        {
            let weights = self.frecency.lock().snapshot_weights(now_sec.max(0) as u64);
            RankContext { frecency: weights }
        } else {
            RankContext::empty()
        };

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
            seq.is_some_and(|s| self.latest_search_seq.load(Ordering::Acquire) > s)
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
            rank_ctx: &ctx,
            within: within.as_deref().map(Vec::as_slice),
            collect_matched,
            cancel: seq.map(|_| &cancel_fn as &(dyn Fn() -> bool + Sync)),
            overlay: Some(&*overlay_guard),
        };
        let result = crate::query::search_with_options(&store, gen, &opts);
        drop(overlay_guard);

        if !result.cancelled && collect_matched {
            if let Some(ref ids) = result.matched_ids {
                *self.narrow_cache.lock() = Some(NarrowCacheEntry {
                    index: Arc::downgrade(&store),
                    query: query.trim().to_string(),
                    type_mask,
                    exts: exts.to_vec(),
                    ids: Arc::new(ids.clone()),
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
        let (store, gen, snapshot) = self.index.store_with_snapshot();
        let roots = self.config.read().roots.clone();
        let key = treemap::make_cache_key(&store, gen, &snapshot, &roots);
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
        }
        guard
            .as_ref()
            .expect("cache was just built")
            .layout(root_path, width, height, max_depth, metric)
    }

    pub fn hydrate_paths(&self, paths: &[String]) -> Vec<Hydrated> {
        let (store, gen) = self.index.store_with_gen();
        if store.is_empty() {
            return Vec::new();
        }
        let (out, mutated) = crate::hydrate::hydrate_paths(&store, paths, gen);
        if mutated {
            self.index.bump_persist_version();
        }
        let missing: Vec<&str> = out
            .iter()
            .filter(|h| h.not_found)
            .map(|h| h.path.as_str())
            .collect();
        if !missing.is_empty() {
            let mut ov = self.overlay.write();
            for p in missing {
                ov.record_removed(p);
            }
            self.index.bump_revision();
        }
        out
    }
}

/// 校验快照条目是否仍处于当前配置的授权根目录内且未被排除。
fn entry_allowed_by_config(path: &str, cfg: &EngineConfig) -> bool {
    let under_root = cfg.roots.iter().any(|root| {
        let r = root.trim_end_matches(['/', '\\']);
        let r = if r.is_empty() && root.starts_with('/') {
            "/"
        } else {
            r
        };
        !r.is_empty() && crate::scanner::is_same_or_under(path, r)
    });
    if !under_root {
        return false;
    }
    let excluded_by_path = cfg.exclude_paths.iter().any(|ex| {
        let e = ex.trim_end_matches(['/', '\\']);
        !e.is_empty() && crate::scanner::is_same_or_under(path, e)
    });
    if excluded_by_path {
        return false;
    }
    // 检查路径中是否包含被排除的目录名。
    for seg in path.split(['/', '\\']) {
        if !seg.is_empty() && crate::blacklist::is_excluded_name(seg, &cfg.exclude_names) {
            return false;
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;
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
            SortSpec::new(SortField::Relevance, false),
            &[],
            SearchMode::Primary,
            0,
        );
        assert_eq!(before.total_matched, 1);

        let hydrated = engine.hydrate_paths(&[missing.to_string()]);
        assert_eq!(hydrated.len(), 1);
        assert!(hydrated[0].not_found);

        let (after, _) = engine.search_with_mode(
            "ghost_report",
            KIND_ALL,
            10,
            SortSpec::new(SortField::Relevance, false),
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
            SortSpec::new(SortField::Relevance, false),
            &[],
            SearchMode::Primary,
            0,
        );
        assert_eq!(res.total_matched, 0);
        let tm = engine.compute_treemap("", 800.0, 600.0, 3, Metric::Bytes);
        assert_eq!(tm.total_bytes, 100);
        assert_eq!(tm.total_files, 1);
    }
}
