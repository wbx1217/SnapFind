use crate::hydrate::Hydrated;
use crate::index::{FileIndex, IndexSnapshot};
use crate::query::{QueryResult, SortSpec};
use crate::scanner::ScanJob;
use crate::snapshot;
use parking_lot::{Mutex, RwLock};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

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

/// 搜索引擎门面：持有扫描根目录、索引与扫描配置，编排扫描 / 查询 / 水合 / 落盘。
pub struct SearchEngine {
    index: Arc<FileIndex>,
    config: RwLock<EngineConfig>,
    /// 串行化快照磁盘写，防止阶段一落盘在阶段二之后 rename 反写覆盖。
    snapshot_io_lock: Mutex<()>,
    /// 单调递增的快照请求序号：后发先至时旧任务自动跳过。
    snapshot_seq: AtomicU64,
    last_save_ms: AtomicU64,
}

impl SearchEngine {
    pub fn new() -> Self {
        Self {
            index: Arc::new(FileIndex::new()),
            config: RwLock::new(EngineConfig::default()),
            snapshot_io_lock: Mutex::new(()),
            snapshot_seq: AtomicU64::new(0),
            last_save_ms: AtomicU64::new(0),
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
    ) -> Result<(), String> {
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
        self.start_scan_with_config(cfg)
    }

    fn start_scan_with_config(self: &Arc<Self>, cfg: EngineConfig) -> Result<(), String> {
        if self.index.is_empty() {
            self.restore_snapshot(&cfg);
        }

        let gen = self.index.begin_generation();
        let job = ScanJob::new(
            cfg.roots,
            cfg.exclude_names,
            cfg.exclude_paths,
            Arc::clone(&self.index),
            gen,
        );
        // 阶段 1 命名空间完成立刻落一次盘（防中途退出白扫）；
        // 阶段 2 元数据校准完成再补落一次盘（force=true，确保真实 mtime/size 持久化）。
        let me_ns = Arc::clone(self);
        let me_cal = Arc::clone(self);
        let job = job.with_callbacks(
            Box::new(move || me_ns.save_snapshot(false)),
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
            crate::log_info!(
                "snapshot restored {} entries in {}ms (config_match={})",
                count,
                started.elapsed().as_millis(),
                loaded.config_matches
            );
        }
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
        let store = self.index.current_store();
        let hash = snapshot::config_hash(&cfg.roots, &cfg.exclude_names, &cfg.exclude_paths);
        let started = std::time::Instant::now();
        match snapshot::save(&path, &store, hash, now as i64) {
            Ok(()) => crate::log_info!(
                "snapshot saved {} entries in {}ms",
                store.len(),
                started.elapsed().as_millis()
            ),
            Err(err) => crate::log_warn!("snapshot save failed: kind={:?}", err.kind()),
        }
    }

    /// 异步落盘（供扫描线程回调使用），通过 `snapshot_io_lock` + `snapshot_seq` 保证顺序不倒挂。
    pub fn save_snapshot(self: &Arc<Self>, force: bool) {
        {
            let cfg = self.config.read();
            if cfg.cache_dir.is_empty() {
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

    /// 同步落盘（供 `flushSnapshot` 在应用退后台前调用，确保落盘完成后再返回）。
    pub fn flush_snapshot_sync(&self) {
        {
            let cfg = self.config.read();
            if cfg.cache_dir.is_empty() {
                return;
            }
        }
        let now = Self::now_ms();
        if let Some((seq, _)) = self.try_claim_save_slot(true, now) {
            self.write_snapshot_locked(seq, now);
        }
    }

    pub fn search(
        &self,
        query: &str,
        type_mask: u32,
        limit: usize,
        spec: SortSpec,
        exts: &[String],
    ) -> (QueryResult, IndexSnapshot) {
        self.index.search(query, type_mask, limit, spec, exts)
    }

    pub fn hydrate_paths(&self, paths: &[String]) -> Vec<Hydrated> {
        let (store, gen) = self.index.store_with_gen();
        if store.is_empty() {
            return Vec::new();
        }
        crate::hydrate::hydrate_paths(&store, paths, gen)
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
