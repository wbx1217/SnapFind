use crate::model::IndexStore;
#[cfg(test)]
use crate::query::{self, SortSpec};
use parking_lot::RwLock;
use std::sync::atomic::{AtomicU32, AtomicU64, AtomicUsize, Ordering};
use std::sync::Arc;

/// 索引状态与不可变快照句柄。
///
/// `generation` / `scanning` / `calibrating` 与 `store` 放在同一把写锁里，
/// 保证「换代」与「旧代提交」严格互斥；而搜索只做 **1 次 `Arc::clone(&data.store)`**
/// （O(1)，消除旧版 20 万次原子增减）。
struct IndexData {
    store: Arc<IndexStore>,
    generation: u64,
    scanning: bool,
    calibrating: bool,
    meta_total: usize,
}

/// 一批扫描的变更统计，用于日志与决定是否推进 revision。
#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
pub struct UpsertStat {
    pub added: usize,
    pub updated: usize,
    pub unchanged: usize,
    pub removed: usize,
}

impl UpsertStat {
    pub fn has_changes(&self) -> bool {
        self.added > 0 || self.updated > 0 || self.removed > 0
    }
}

/// 索引状态快照：所有字段来自同一时刻，供 `getStatus` / `search` 使用。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct IndexSnapshot {
    pub scanning: bool,
    pub calibrating: bool,
    pub meta_done: usize,
    pub meta_total: usize,
    pub count: usize,
    pub revision: u32,
}

/// 纯内存索引门面：持有不可变 `Arc<IndexStore>` 快照与代际门禁。
pub struct FileIndex {
    data: RwLock<IndexData>,
    /// 镜像当前代数，供扫描线程做无锁 stale 检查与校准进度门禁。
    gen_atomic: AtomicU64,
    /// 本代已完成 stat 的条目数（无锁原子累加，校准期间零写锁争抢）。
    meta_done: AtomicUsize,
    /// 索引内容版本号：`u32` 与 JS number 一一对应。
    revision: AtomicU32,
    /// 持久化数据代数：命名空间提交、校准或水合写入新元数据时递增，用于跳过无变化的重复快照落盘。
    persist_version: AtomicU64,
}

impl FileIndex {
    pub fn new() -> Self {
        Self {
            data: RwLock::new(IndexData {
                store: Arc::new(IndexStore::empty()),
                generation: 0,
                scanning: false,
                calibrating: false,
                meta_total: 0,
            }),
            gen_atomic: AtomicU64::new(0),
            meta_done: AtomicUsize::new(0),
            revision: AtomicU32::new(0),
            persist_version: AtomicU64::new(0),
        }
    }

    #[inline]
    pub fn persist_version(&self) -> u64 {
        self.persist_version.load(Ordering::Acquire)
    }

    #[inline]
    pub fn bump_persist_version(&self) {
        self.persist_version.fetch_add(1, Ordering::AcqRel);
    }

    pub fn len(&self) -> usize {
        self.data.read().store.len()
    }

    #[allow(dead_code)]
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    #[cfg(test)]
    pub fn revision(&self) -> u32 {
        self.revision.load(Ordering::Relaxed)
    }

    pub(crate) fn bump_revision(&self) {
        self.revision.fetch_add(1, Ordering::Relaxed);
    }

    /// 一次性取齐状态快照。
    pub fn snapshot(&self) -> IndexSnapshot {
        let data = self.data.read();
        let done = self.meta_done.load(Ordering::Relaxed).min(data.meta_total);
        IndexSnapshot {
            scanning: data.scanning,
            calibrating: data.calibrating,
            meta_done: done,
            meta_total: data.meta_total,
            count: data.store.len(),
            revision: self.revision.load(Ordering::Relaxed),
        }
    }

    /// O(1) 取当前不可变存储快照（只做 1 次 `Arc::clone`）。
    pub fn current_store(&self) -> Arc<IndexStore> {
        Arc::clone(&self.data.read().store)
    }

    pub fn store_with_snapshot(&self) -> (Arc<IndexStore>, u64, IndexSnapshot) {
        let data = self.data.read();
        let done = self.meta_done.load(Ordering::Relaxed).min(data.meta_total);
        let snap = IndexSnapshot {
            scanning: data.scanning,
            calibrating: data.calibrating,
            meta_done: done,
            meta_total: data.meta_total,
            count: data.store.len(),
            revision: self.revision.load(Ordering::Relaxed),
        };
        (Arc::clone(&data.store), data.generation, snap)
    }

    /// 同一次读锁内取不可变存储快照与当前代数。
    pub fn store_with_gen(&self) -> (Arc<IndexStore>, u64) {
        let data = self.data.read();
        (Arc::clone(&data.store), data.generation)
    }

    /// 开启新一代扫描：在写锁内同时推进代数、置位 `scanning`、复位 `calibrating`。
    pub fn begin_generation(&self) -> u64 {
        let mut guard = self.data.write();
        guard.generation = guard.generation.wrapping_add(1);
        if guard.generation == 0 {
            guard.generation = 1;
        }
        guard.scanning = true;
        guard.calibrating = false;
        guard.meta_total = 0;
        self.meta_done.store(0, Ordering::Relaxed);
        self.gen_atomic.store(guard.generation, Ordering::Release);
        guard.generation
    }

    /// 无锁快速 stale 检查。
    #[inline]
    pub fn generation(&self) -> u64 {
        self.gen_atomic.load(Ordering::Acquire)
    }

    /// 线程创建失败、无可遍历根或异常退出时复位当前代状态。
    pub fn abort_generation(&self, gen: u64) {
        let mut guard = self.data.write();
        if gen == guard.generation {
            guard.scanning = false;
            guard.calibrating = false;
        }
    }

    /// 命名空间阶段提交：原子切换为新的紧凑 `IndexStore`，宣布「索引可搜」并进入后台校准。
    ///
    /// 返回 `Some(Arc<IndexStore>)` 交给阶段 2 直接锁外按目录 `fstatat`；
    /// 返回 `None` 表示已被更新的一代取代。
    pub fn commit_namespace(
        &self,
        gen: u64,
        new_store: IndexStore,
        changed: bool,
    ) -> Option<Arc<IndexStore>> {
        let mut guard = self.data.write();
        if gen != guard.generation {
            return None;
        }
        let total = new_store.len();
        let arc = Arc::new(new_store);
        let old_store = std::mem::replace(&mut guard.store, Arc::clone(&arc));
        let was_empty = old_store.is_empty();
        guard.scanning = false;
        guard.calibrating = total > 0;
        guard.meta_total = total;
        self.meta_done.store(0, Ordering::Relaxed);
        if changed {
            self.bump_revision();
        }
        if changed || (was_empty && total > 0) {
            self.bump_persist_version();
        }
        drop(guard);
        // 在写锁外释放旧索引，避免释放数十 MB 时阻塞并发搜索读锁。
        drop(old_store);
        Some(arc)
    }

    /// 零拷贝热切换（`Owned -> Mapped`）：仅当当前前台 `store` 仍持有同一份 `metas` `Arc`
    /// 时替换（无更新代次介入），不推进 `revision`（数据完全等价、UI 零闪烁），并立刻释放原 Owned 堆内存。
    pub fn swap_mapped_store(
        &self,
        expected_metas: &Arc<Vec<crate::model::MetaCell>>,
        mapped: IndexStore,
    ) -> bool {
        let old_store = {
            let mut guard = self.data.write();
            if !Arc::ptr_eq(&guard.store.metas, expected_metas) {
                return false;
            }
            std::mem::replace(&mut guard.store, Arc::new(mapped))
        };
        drop(old_store);
        true
    }

    /// 热目录优先校准完成首批后触发一次轻量刷新，让默认 `SORT_MTIME` 前 200 条尽快就位。
    pub fn notify_hot_calibrated(&self, gen: u64) {
        if self.generation() == gen {
            self.bump_revision();
        }
    }

    /// 累加本代已完成校准的条目数：持共享读锁检查代数，避免旧代 worker
    /// 在 `begin_generation()` 重置 `meta_done` 后误污染新一代进度。
    /// 仅当本批有真实新变化元数据（`mutated=true`）时推进 `persist_version`，保证零变动增量启动零写盘。
    #[inline]
    pub fn advance_calibration(&self, gen: u64, done: usize, mutated: bool) {
        let guard = self.data.read();
        if guard.generation == gen {
            self.meta_done.fetch_add(done, Ordering::Relaxed);
            if mutated {
                self.bump_persist_version();
            }
        }
    }

    /// 元数据校准结束：复位 `calibrating`。仅在有真实元数据变更时推进 `persist_version`。
    pub fn finish_calibration(&self, gen: u64, mutated: bool) -> bool {
        let mut guard = self.data.write();
        if gen != guard.generation {
            return false;
        }
        guard.calibrating = false;
        self.meta_done.store(guard.meta_total, Ordering::Relaxed);
        if mutated {
            self.bump_persist_version();
        }
        true
    }

    /// 冷启动从快照恢复条目。所有条目的 `state` 为 0（草稿态）。
    /// 仅当索引仍处于初始空态（未开始扫描/校准且未建立过索引）时才写入，
    /// 防止并发 `start_scan` 时慢速磁盘恢复覆盖已提交的新索引。
    pub fn restore(&self, store: IndexStore) -> bool {
        let store = Arc::new(store);
        let mut guard = self.data.write();
        if !guard.store.is_empty() || guard.scanning || guard.calibrating || guard.generation != 0 {
            return false;
        }
        guard.meta_total = store.len();
        self.meta_done.store(0, Ordering::Relaxed);
        let old_store = std::mem::replace(&mut guard.store, store);
        self.bump_revision();
        drop(guard);
        drop(old_store);
        true
    }

    /// O(1) 取快照后锁外执行搜索，并连同同一读锁下的状态快照一并返回，
    /// 保证 `count`/`scanning` 与本批命中严格一致（不会出现 `total_matched > count`）。
    #[cfg(test)]
    pub fn search(
        &self,
        query: &str,
        type_mask: u32,
        limit: usize,
        spec: SortSpec,
        exts: &[String],
    ) -> (query::QueryResult, IndexSnapshot) {
        let (store, gen, snap) = self.store_with_snapshot();
        (
            query::search(&store, gen, query, type_mask, limit, spec, exts),
            snap,
        )
    }

    #[cfg(test)]
    pub fn search_with_options(
        &self,
        opts: &query::SearchOptions<'_>,
    ) -> (query::QueryResult, IndexSnapshot) {
        let (store, gen, snap) = self.store_with_snapshot();
        (query::search_with_options(&store, gen, opts), snap)
    }

    #[cfg(test)]
    pub fn paths(&self) -> Vec<String> {
        let store = self.current_store();
        (0..store.len()).map(|i| store.full_path(i)).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::IndexBuilder;
    use std::sync::{Arc as StdArc, Barrier};
    use std::thread;

    fn make_store(paths: &[&str]) -> IndexStore {
        let mut b = IndexBuilder::with_capacity(paths.len());
        for p in paths {
            b.push_path(p, 1, 0, 100);
        }
        b.finish()
    }

    #[test]
    fn commit_namespace_publishes_and_enters_calibration() {
        let index = FileIndex::new();
        let g1 = index.begin_generation();
        assert!(index.snapshot().scanning);
        assert!(!index.snapshot().calibrating);

        let store = index
            .commit_namespace(g1, make_store(&["/a", "/b", "/c"]), true)
            .expect("当前代提交必须成功");
        assert_eq!(store.len(), 3);
        let mid = index.snapshot();
        assert!(!mid.scanning, "命名空间提交后即可搜");
        assert!(mid.calibrating);
        assert_eq!(mid.meta_total, 3);
        assert_eq!(mid.count, 3);
        assert_eq!(mid.revision, 1);

        index.advance_calibration(g1, 2, true);
        assert_eq!(index.snapshot().meta_done, 2);
        assert!(index.finish_calibration(g1, true));
        let done = index.snapshot();
        assert!(!done.calibrating);
        assert_eq!(done.meta_done, 3);
    }

    #[test]
    fn stale_generation_cannot_commit_or_finish() {
        let index = StdArc::new(FileIndex::new());
        let barrier = StdArc::new(Barrier::new(2));
        let g1 = index.begin_generation();

        let idx2 = StdArc::clone(&index);
        let b2 = StdArc::clone(&barrier);
        let old = thread::spawn(move || {
            b2.wait();
            idx2.commit_namespace(g1, make_store(&["/old"]), true)
        });

        let g2 = index.begin_generation();
        assert!(index
            .commit_namespace(g2, make_store(&["/a", "/c"]), true)
            .is_some());
        barrier.wait();

        assert!(old.join().unwrap().is_none(), "旧代提交必须被拒绝");
        assert!(!index.finish_calibration(g1, true), "旧代不能结束新代校准");
        assert!(index.snapshot().calibrating);

        let mut paths = index.paths();
        paths.sort();
        assert_eq!(paths, vec!["/a", "/c"]);
        assert!(index.finish_calibration(g2, true));
        assert!(!index.snapshot().calibrating);
    }

    #[test]
    fn unchanged_rescan_does_not_bump_revision() {
        let index = FileIndex::new();
        let g1 = index.begin_generation();
        index.commit_namespace(g1, make_store(&["/a", "/b"]), true);
        let rev = index.revision();

        let g2 = index.begin_generation();
        index.commit_namespace(g2, make_store(&["/a", "/b"]), false);
        assert_eq!(index.revision(), rev);
    }

    #[test]
    fn abort_generation_clears_only_current_gen() {
        let index = FileIndex::new();
        let g1 = index.begin_generation();
        let g2 = index.begin_generation();
        index.abort_generation(g1);
        assert!(index.snapshot().scanning);
        index.abort_generation(g2);
        assert!(!index.snapshot().scanning);
    }
}
