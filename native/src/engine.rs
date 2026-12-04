use crate::index::FileIndex;
use crate::model::SearchHit;
use crate::scanner::ScanJob;
use parking_lot::RwLock;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

#[cfg(test)]
use crate::model::FileEntry;

/// 搜索引擎门面：持有扫描根目录、索引与扫描状态，编排扫描与查询。
pub struct SearchEngine {
    index: Arc<FileIndex>,
    generation: Arc<AtomicU64>,
    scanning: Arc<RwLock<bool>>,
    roots: RwLock<Vec<String>>,
    exclude_names: RwLock<Vec<String>>,
    exclude_paths: RwLock<Vec<String>>,
}

impl SearchEngine {
    pub fn new() -> Self {
        Self {
            index: Arc::new(FileIndex::new()),
            generation: Arc::new(AtomicU64::new(0)),
            scanning: Arc::new(RwLock::new(false)),
            roots: RwLock::new(Vec::new()),
            exclude_names: RwLock::new(Vec::new()),
            exclude_paths: RwLock::new(Vec::new()),
        }
    }

    pub fn is_scanning(&self) -> bool {
        *self.scanning.read()
    }

    pub fn entry_count(&self) -> usize {
        self.index.len()
    }

    pub fn roots(&self) -> Vec<String> {
        self.roots.read().clone()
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

    /// 启动后台扫描。每次调用递增 generation，旧扫描线程检测到代数变化会自动退出。
    pub fn start_scan(self: &Arc<Self>) {
        let gen = self.generation.fetch_add(1, Ordering::SeqCst) + 1;
        *self.scanning.write() = true;
        self.index.clear();

        let roots = self.roots.read().clone();
        let exclude_names = self.exclude_names.read().clone();
        let exclude_paths = self.exclude_paths.read().clone();
        ScanJob::new(
            roots,
            exclude_names,
            exclude_paths,
            Arc::clone(&self.index),
            Arc::clone(&self.generation),
            Arc::clone(&self.scanning),
            gen,
        )
        .spawn();
    }

    pub fn search(&self, query: &str, type_mask: u32, limit: usize) -> Vec<SearchHit> {
        self.index.search(query, type_mask, limit)
    }

    #[cfg(test)]
    pub fn seed_for_test(&self, entries: Vec<FileEntry>) {
        self.index.replace(entries);
    }
}
