use crate::hydrate::HYDRATE_LIMIT;
use crate::index::{FileIndex, IndexSnapshot};
use crate::model::FileEntry;
use crate::query::{QueryResult, SortSpec};
use crate::scanner::ScanJob;
use parking_lot::RwLock;
use std::sync::Arc;

#[cfg(test)]
use crate::model::MetaCell;

/// 搜索引擎门面：持有扫描根目录、索引与扫描配置，编排扫描 / 查询 / 水合。
///
/// 代际、scanning、revision 的真相全在 `FileIndex` 的一把写锁里，这里只做转发；
/// 不另存一份状态，避免两份真相互相打架。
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

    pub fn search(&self, query: &str, type_mask: u32, limit: usize, spec: SortSpec) -> QueryResult {
        self.index.search(query, type_mask, limit, spec)
    }

    /// 当前代。
    pub fn generation(&self) -> u64 {
        self.index.generation()
    }

    /// 元数据进度：(已确认条数, 总数)。
    pub fn meta_progress(&self) -> (usize, usize) {
        let gen = self.index.generation();
        self.index.meta_progress(gen)
    }

    /// 视口水合：按 path 解析出条目，锁外 stat，无锁写回。
    ///
    /// 返回 (entry, size, mtime, verified)。上限 64 条，超出部分忽略。
    ///
    /// 已确认的条目也会原样返回（带当前值），否则 UI 传 32 条上来、
    /// 其中一半已确认时，那一半会拿不到值而一直显示旧内容。
    pub fn hydrate_paths(&self, paths: &[String]) -> Vec<(Arc<FileEntry>, u64, i64, bool)> {
        let gen = self.index.generation();
        let entries = self.index.entries_by_paths(paths);
        if entries.is_empty() {
            return Vec::new();
        }
        // 只对「未确认」的做 stat；已确认的直接读原子值。
        let stale = crate::hydrate::take_unverified(&entries, gen, HYDRATE_LIMIT);
        let mut stats: Vec<(Arc<FileEntry>, u64, i64, bool)> = Vec::with_capacity(stale.len());
        if !stale.is_empty() {
            for h in crate::hydrate::hydrate(&stale, gen) {
                stats.push((h.entry, h.size, h.mtime, h.verified));
            }
        }

        entries
            .into_iter()
            .take(HYDRATE_LIMIT)
            .map(|e| {
                // 若刚才 stat 过，用最新结果；否则读原子值。
                match stats.iter().find(|(x, ..)| Arc::ptr_eq(x, &e)) {
                    Some((_, size, mtime, verified)) => (e, *size, *mtime, *verified),
                    None => {
                        let (size, mtime) = e.meta.load();
                        let verified = e.meta.is_verified(gen);
                        (e, size, mtime, verified)
                    }
                }
            })
            .collect()
    }

    #[cfg(test)]
    pub fn seed_for_test(&self, mut entries: Vec<FileEntry>) {
        let gen = self.index.begin_generation();
        self.index.upsert_batch(&mut entries, gen);
    }

    #[cfg(test)]
    pub fn index_for_test(&self) -> &FileIndex {
        &self.index
    }
}

/// 供测试构造带元数据的条目。
#[cfg(test)]
pub fn test_entry(name: &str, size: u64, mtime: i64) -> FileEntry {
    let mut e = FileEntry::new(
        name.to_string(),
        Arc::from(format!("/tmp/{name}")),
        name.to_ascii_lowercase(),
        crate::file_kind::KIND_DOCUMENT,
    );
    e.meta = MetaCell::new(size, mtime);
    e
}
