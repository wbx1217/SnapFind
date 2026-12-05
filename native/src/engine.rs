use crate::hydrate::HYDRATE_LIMIT;
use crate::index::{FileIndex, IndexSnapshot};
use crate::model::FileEntry;
use crate::query::{QueryResult, SortSpec};
use crate::scanner::ScanJob;
use crate::snapshot;
use parking_lot::RwLock;
use std::sync::Arc;

#[cfg(test)]
use crate::model::MetaCell;

/// 快照落盘的最小间隔。扫描分两个阶段、应用切后台都会触发保存，
/// 不加节流会在几秒内反复写 7MB。
const SNAPSHOT_MIN_INTERVAL_MS: u64 = 10_000;

/// 搜索引擎门面：持有扫描根目录、索引与扫描配置，编排扫描 / 查询 / 水合 / 落盘。
///
/// 代际、scanning、revision 的真相全在 `FileIndex` 的一把写锁里，这里只做转发；
/// 不另存一份状态，避免两份真相互相打架。
pub struct SearchEngine {
    index: Arc<FileIndex>,
    roots: RwLock<Vec<String>>,
    exclude_names: RwLock<Vec<String>>,
    exclude_paths: RwLock<Vec<String>>,
    /// 快照所在目录。空串表示不启用快照（没有可写沙箱路径时）。
    cache_dir: RwLock<String>,
    /// 上次落盘的时刻（ms）。用于节流，0 表示从未写过。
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

    pub fn set_cache_dir(&self, dir: String) {
        *self.cache_dir.write() = dir;
    }

    /// 启动后台扫描。
    ///
    /// 先由索引在写锁内开启新一代（旧任务此后的写入与提交都会被门禁拒绝），
    /// 再 spawn 线程。线程创建失败返回 `Err` 而不是 panic：NAPI 是 extern "C" 边界，
    /// panic 穿过去是 UB。失败时复位 `scanning`，UI 不会永远停在「索引中」。
    ///
    /// 这里**不清空索引**：扫描线程把结果原地合并进来，条目数在重扫期间保持稳定。
    pub fn start_scan(self: &Arc<Self>) -> Result<(), String> {
        // 首次启动（索引还空）先尝试读快照：命中就能在 200ms 内出结果，
        // 随后的扫描负责把它校准成最新。已经有数据（重新扫描）时跳过。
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
        // 扫描成功后落盘快照。回调里只持有 Arc<Self>，不捕获任何借用。
        let me = Arc::clone(self);
        let job = job.with_done_callback(Box::new(move || me.save_snapshot(false)));
        if let Err(err) = job.spawn() {
            self.index.abort_generation(gen);
            return Err(format!("failed to spawn scanner thread: {err}"));
        }
        Ok(())
    }

    /// 快照文件路径。`cache_dir` 为空时不启用。
    fn snapshot_path(&self) -> Option<std::path::PathBuf> {
        let dir = self.cache_dir.read().clone();
        if dir.is_empty() {
            return None;
        }
        Some(std::path::Path::new(&dir).join(snapshot::SNAPSHOT_FILE))
    }

    /// 当前扫描配置的指纹，用于诊断快照是否在同一个范围下产生。
    fn current_config_hash(&self) -> u64 {
        // 刻意逐个 clone 后立即释放：一次同时持有三把读锁会给出
        // 「可以嵌套取锁」的错误示范，将来任何人在 set_* 里顺手多读一把就是 ABBA。
        let roots = self.roots.read().clone();
        let names = self.exclude_names.read().clone();
        let paths = self.exclude_paths.read().clone();
        snapshot::config_hash(&roots, &names, &paths)
    }

    /// 读快照并灌进索引。失败静默忽略：没快照只是慢一点，不该打扰用户。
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
        // 所有条目的 verified_gen 都是 0，因此下一次 begin_generation 之后
        // 它们自然全部处于「未确认」，由扫描逐条覆盖。
        self.index.restore(loaded.entries);
        crate::log_info!(
            "snapshot restored {} entries in {}ms (config_match={})",
            count,
            started.elapsed().as_millis(),
            loaded.config_matches
        );
    }

    /// 把当前索引落盘。会做节流，且在后台线程里执行，不阻塞调用方。
    ///
    /// `force` 用于「应用切后台」这类关键时机（可能之后就没机会了）。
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

        let index = Arc::clone(&self.index);
        let hash = self.current_config_hash();
        let saved_at = now as i64;
        // 拷贝一份 Arc 列表：排序与序列化都要时间，不能持有索引读锁做这些。
        let entries: Vec<Arc<FileEntry>> = index.snapshot_all();
        let spawned = std::thread::Builder::new()
            .name("filesearch-snapshot".to_string())
            .spawn(move || {
                let started = std::time::Instant::now();
                match snapshot::save(&path, &entries, hash, saved_at) {
                    Ok(()) => crate::log_info!(
                        "snapshot saved {} entries in {}ms",
                        entries.len(),
                        started.elapsed().as_millis()
                    ),
                    Err(err) => crate::log_info!("snapshot save failed: {err}"),
                }
            });
        if spawned.is_err() {
            // 存不下来不影响任何功能，下一次再说。
            crate::log_info!("snapshot thread spawn failed");
        }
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
        if stale.is_empty() {
            return entries
                .into_iter()
                .take(HYDRATE_LIMIT)
                .map(|e| {
                    let (size, mtime) = e.meta.load();
                    let verified = e.meta.is_verified(gen);
                    (e, size, mtime, verified)
                })
                .collect();
        }

        // 刚 stat 出来的结果按 path 建索引，避免对每条都线性查找一遍（O(n²)）。
        // key 用 Arc<str> 而不是 &str：Hybrided 的 entry 活不过循环，
        // 而 Arc 克隆只是加引用计数，比复制字符串便宜。
        let mut fresh: std::collections::HashMap<Arc<str>, (u64, i64, bool)> =
            std::collections::HashMap::with_capacity(stale.len());
        for h in crate::hydrate::hydrate(&stale, gen) {
            fresh.insert(Arc::clone(&h.entry.path), (h.size, h.mtime, h.verified));
        }

        entries
            .into_iter()
            .take(HYDRATE_LIMIT)
            .map(|e| match fresh.get(&e.path) {
                Some((size, mtime, verified)) => (e, *size, *mtime, *verified),
                None => {
                    let (size, mtime) = e.meta.load();
                    let verified = e.meta.is_verified(gen);
                    (e, size, mtime, verified)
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
