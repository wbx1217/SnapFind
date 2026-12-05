use crate::index::{FileIndex, IndexSnapshot};
use crate::model::SearchHit;
use crate::scanner::ScanJob;
use parking_lot::RwLock;
use std::sync::Arc;

#[cfg(test)]
use crate::model::FileEntry;

/// 搜索引擎门面：持有扫描根目录、索引与扫描状态，编排扫描与查询。
///
/// 代际、scanning、revision 的真相全在 `FileIndex` 的一把写锁里，这里只做转发；
/// 不再另存一份 `AtomicU64 generation` / `RwLock<bool>`，避免两份状态互相打架。
pub struct SearchEngine {
    index: Arc<FileIndex>,
    roots: RwLock<Vec<String>>,
    exclude_names: RwLock<Vec<String>>,
    exclude_paths: RwLock<Vec<String>>,
}

impl SearchEngine {
    pub fn new() -> Self {
        Self {
            index: Arc::new(FileIndex::new()),
            roots: RwLock::new(Vec::new()),
            exclude_names: RwLock::new(Vec::new()),
            exclude_paths: RwLock::new(Vec::new()),
        }
    }

    /// 一次性取齐状态快照 + 根目录，供 `getStatus` 使用。
    /// 快照内部由 `FileIndex` 保证同一时刻，roots 是低频配置，单独读不会造成状态错乱。
    pub fn status(&self) -> (IndexSnapshot, Vec<String>) {
        (self.index.snapshot(), self.roots.read().clone())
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

    /// 启动后台扫描。
    ///
    /// 先由索引在写锁内开启新一代（旧任务此后的写入与提交都会被门禁拒绝），
    /// 再 spawn 线程。线程创建失败返回 `Err` 而不是 panic：NAPI 是 extern "C" 边界，
    /// panic 穿过去是 UB。失败时复位 `scanning`，UI 不会永远停在「索引中」。
    ///
    /// 这里**不清空索引**：扫描线程把结果原地合并进来，条目数在重扫期间保持稳定。
    pub fn start_scan(self: &Arc<Self>) -> Result<(), String> {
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
        if let Err(err) = job.spawn() {
            self.index.abort_generation(gen);
            return Err(format!("failed to spawn scanner thread: {err}"));
        }
        Ok(())
    }

    pub fn search(&self, query: &str, type_mask: u32, limit: usize) -> Vec<SearchHit> {
        self.index.search(query, type_mask, limit)
    }

    #[cfg(test)]
    pub fn seed_for_test(&self, mut entries: Vec<FileEntry>) {
        let gen = self.index.begin_generation();
        self.index.upsert_batch(&mut entries, gen);
    }
}
