use crate::hydrate::Hydrated;
use crate::index::{FileIndex, IndexSnapshot};
use crate::query::{QueryResult, SortSpec};
use crate::scanner::ScanJob;
use crate::snapshot;
use parking_lot::RwLock;
use std::sync::Arc;

/// 快照落盘的最小间隔（非 force 时节流）。
const SNAPSHOT_MIN_INTERVAL_MS: u64 = 10_000;

/// 搜索引擎门面：持有扫描根目录、索引与扫描配置，编排扫描 / 查询 / 水合 / 落盘。
pub struct SearchEngine {
    index: Arc<FileIndex>,
    roots: RwLock<Vec<String>>,
    exclude_names: RwLock<Vec<String>>,
    exclude_paths: RwLock<Vec<String>>,
    cache_dir: RwLock<String>,
    last_save_ms: std::sync::atomic::AtomicU64,
}

impl SearchEngine {
    pub fn new() -> Self {
        Self {
            index: Arc::new(FileIndex::new()),
            roots: RwLock::new(Vec::new()),
            exclude_names: RwLock::new(Vec::new()),
            exclude_paths: RwLock::new(Vec::new()),
            cache_dir: RwLock::new(String::new()),
            last_save_ms: std::sync::atomic::AtomicU64::new(0),
        }
    }

    pub fn status(&self) -> (IndexSnapshot, Vec<String>) {
        (self.index.snapshot(), self.roots.read().clone())
    }

    pub fn snapshot(&self) -> IndexSnapshot {
        self.index.snapshot()
    }

    pub fn set_roots(&self, roots: Vec<String>) {
        *self.roots.write() = roots;
    }

    pub fn set_exclude_names(&self, names: Vec<String>) {
        *self.exclude_names.write() = names;
    }

    pub fn set_exclude_paths(&self, paths: Vec<String>) {
        *self.exclude_paths.write() = paths;
    }

    pub fn set_cache_dir(&self, dir: String) {
        *self.cache_dir.write() = dir;
    }

    pub fn start_scan(self: &Arc<Self>) -> Result<(), String> {
        if self.index.is_empty() {
            self.restore_snapshot();
        }

        let gen = self.index.begin_generation();
        let roots = self.roots.read().clone();
        let exclude_names = self.exclude_names.read().clone();
        let exclude_paths = self.exclude_paths.read().clone();
        let job = ScanJob::new(
            roots,
            exclude_names,
            exclude_paths,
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
            return Err(format!("failed to spawn scanner thread: {err}"));
        }
        Ok(())
    }

    fn snapshot_path(&self) -> Option<std::path::PathBuf> {
        let dir = self.cache_dir.read().clone();
        if dir.is_empty() {
            return None;
        }
        Some(std::path::Path::new(&dir).join(snapshot::SNAPSHOT_FILE))
    }

    fn current_config_hash(&self) -> u64 {
        let roots = self.roots.read().clone();
        let names = self.exclude_names.read().clone();
        let paths = self.exclude_paths.read().clone();
        snapshot::config_hash(&roots, &names, &paths)
    }

    fn restore_snapshot(&self) {
        let Some(path) = self.snapshot_path() else {
            return;
        };
        let started = std::time::Instant::now();
        let hash = self.current_config_hash();
        let Some(loaded) = snapshot::load(&path, hash) else {
            return;
        };
        let count = loaded.entries.len();
        if count == 0 {
            return;
        }
        self.index.restore(loaded.entries);
        crate::log_info!(
            "snapshot restored {} entries in {}ms (config_match={})",
            count,
            started.elapsed().as_millis(),
            loaded.config_matches
        );
    }

    pub fn save_snapshot(self: &Arc<Self>, force: bool) {
        let Some(path) = self.snapshot_path() else {
            return;
        };
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0);
        if !force {
            let last = self.last_save_ms.load(std::sync::atomic::Ordering::Relaxed);
            if now.saturating_sub(last) < SNAPSHOT_MIN_INTERVAL_MS {
                return;
            }
        }
        self.last_save_ms
            .store(now, std::sync::atomic::Ordering::Relaxed);

        let store = self.index.current_store();
        let hash = self.current_config_hash();
        let saved_at = now as i64;
        let spawned = std::thread::Builder::new()
            .name("filesearch-snapshot".to_string())
            .spawn(move || {
                let started = std::time::Instant::now();
                match snapshot::save(&path, &store, hash, saved_at) {
                    Ok(()) => crate::log_info!(
                        "snapshot saved {} entries in {}ms",
                        store.len(),
                        started.elapsed().as_millis()
                    ),
                    Err(err) => crate::log_info!("snapshot save failed: {err}"),
                }
            });
        if spawned.is_err() {
            crate::log_info!("snapshot thread spawn failed");
        }
    }

    pub fn search(
        &self,
        query: &str,
        type_mask: u32,
        limit: usize,
        spec: SortSpec,
        exts: &[String],
    ) -> (QueryResult, u64) {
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
