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
    /// 最近一次扫描的错误摘要（空串 = 无错误）；`all roots failed: ...` / `partial scan: ...`。
    error: String,
    /// 最近一次扫描的失败计数（目录读取失败 + root 不可读 + stat 失败）。
    failed_count: u32,
    /// 是否发生过非 NotFound 的目录读取失败（此状态下禁止写快照，避免不完整索引覆盖好快照）。
    walk_degraded: bool,
    /// 当前 `store` 所对应扫描配置的指纹（0 = 未知/测试手工提交）。
    ///
    /// 与 `store` 放在同一把写锁内，保证快照落盘时取到的 `(store, config_hash)`
    /// 永远来自同一次提交/恢复；绝不能把旧 store 与待提交的新配置配对。
    config_hash: u64,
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
    pub failed_count: u32,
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
                error: String::new(),
                failed_count: 0,
                walk_degraded: false,
                config_hash: 0,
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
            failed_count: data.failed_count,
        }
    }

    /// 最近一次扫描的错误摘要（空串 = 无错误）。
    pub fn error_text(&self) -> String {
        self.data.read().error.clone()
    }

    /// 非 NotFound 的目录读取失败是否发生：发生时禁止落盘，避免用不完整快照覆盖好快照。
    pub fn has_walk_degraded(&self) -> bool {
        self.data.read().walk_degraded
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
            failed_count: data.failed_count,
        };
        (Arc::clone(&data.store), data.generation, snap)
    }

    /// 同一次读锁内取不可变存储快照与当前代数。
    pub fn store_with_gen(&self) -> (Arc<IndexStore>, u64) {
        let data = self.data.read();
        (Arc::clone(&data.store), data.generation)
    }

    /// 同一次读锁内取当前 store 与其对应的配置指纹（0 = 未知/测试手工提交）。
    #[cfg(test)]
    pub fn store_with_config_hash(&self) -> (Arc<IndexStore>, u64) {
        let data = self.data.read();
        (Arc::clone(&data.store), data.config_hash)
    }

    /// 当前 store 对应的配置指纹（0 = 未知/测试手工提交）。
    #[inline]
    pub fn store_config_hash(&self) -> u64 {
        self.data.read().config_hash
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
        // 新一代扫描开始时清空上一代的错误/失败计数，避免旧错误污染进行中的新扫描。
        guard.error.clear();
        guard.failed_count = 0;
        guard.walk_degraded = false;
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

    /// 零拷贝目录探针短路完成：不替换 `store`、不清空 `prune_baseline_hash`，
    /// 仅结束 `scanning` 并在实际有 Overlay 增量变动时推进 `revision`。
    pub fn finish_probe(&self, gen: u64, changed: bool) -> bool {
        let mut guard = self.data.write();
        if gen != guard.generation {
            return false;
        }
        guard.scanning = false;
        guard.calibrating = false;
        if changed {
            self.revision.fetch_add(1, Ordering::Relaxed);
        }
        true
    }

    /// 登记本代扫描的健康状态（仅当前代生效）。
    ///
    /// - `failed_count`: 失败计数（目录读取 + 根不可读 + stat 失败）
    /// - `error`: 空串表示成功；`all roots failed: ...` 表示全部根不可读（旧 store 保留）；
    ///   `partial scan: ...` 表示部分失败（新 store 已提交，或 stat 有失败）
    /// - `walk_degraded`: 存在非 NotFound 的目录读取失败 → 禁止写快照
    pub fn report_scan_health(&self, gen: u64, failed_count: u32, error: String, walk_degraded: bool) {
        let mut guard = self.data.write();
        if guard.generation == gen {
            guard.failed_count = failed_count;
            guard.error = error;
            guard.walk_degraded = walk_degraded;
        }
    }

    /// 命名空间阶段提交：原子切换为新的紧凑 `IndexStore`，宣布「索引可搜」并进入后台校准。
    ///
    /// 返回 `Some(Arc<IndexStore>)` 交给阶段 2 直接锁外按目录 `fstatat`；
    /// 返回 `None` 表示已被更新的一代取代。
    #[allow(dead_code)]
    pub fn commit_namespace(
        &self,
        gen: u64,
        new_store: IndexStore,
        changed: bool,
    ) -> Option<Arc<IndexStore>> {
        self.commit_namespace_with_config(gen, new_store, changed, 0)
    }

    /// 命名空间阶段提交（带配置指纹）：`store` 与 `config_hash` 在同一把写锁内原子发布。
    /// 扫描/空范围提交必须走这里，保证后续快照落盘永远使用该 store 自己的配置指纹。
    pub fn commit_namespace_with_config(
        &self,
        gen: u64,
        new_store: IndexStore,
        changed: bool,
        config_hash: u64,
    ) -> Option<Arc<IndexStore>> {
        let mut guard = self.data.write();
        if gen != guard.generation {
            return None;
        }
        let total = new_store.len();
        let arc = Arc::new(new_store);
        let old_store = std::mem::replace(&mut guard.store, Arc::clone(&arc));
        guard.config_hash = config_hash;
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
    /// 供快照落盘原子采样 `(store, config_hash, generation, calibrating)`，消除多次读锁之间的代次漂移。
    pub fn store_for_snapshot(&self) -> (Arc<IndexStore>, u64, u64, bool) {
        let guard = self.data.read();
        (
            Arc::clone(&guard.store),
            guard.config_hash,
            guard.generation,
            guard.calibrating,
        )
    }

    pub fn swap_mapped_store(
        &self,
        expected_metas: &Arc<crate::model::MetaStore>,
        expected_write_seq: u64,
        expected_gen: u64,
        mapped: IndexStore,
    ) -> bool {
        let old_store = {
            let mut guard = self.data.write();
            if !Arc::ptr_eq(&guard.store.metas, expected_metas) {
                return false;
            }
            // 若新 store 直接挂了只读 MappedMeta，必须确保落盘期间无并发水合写入或换代，否则会丢失补丁。
            if mapped.is_meta_mapped()
                && (guard.calibrating
                    || guard.generation != expected_gen
                    || guard.store.metas.write_seq() != expected_write_seq)
            {
                return false;
            }
            std::mem::replace(&mut guard.store, Arc::new(mapped))
        };
        drop(old_store);
        true
    }

    /// 阶段二校准落盘后热切换元数据后端（`Mutable -> Mapped`）或重写带水合补丁的新 `.meta`：
    /// 仅当当前前台仍指向同一 `ro_id`、`expected_gen`、`expected_metas` 且无并发水合写入时替换，
    /// 释放旧 `Mutable` 匿名堆与 `dir_metas`；若旧 `metas` 本身也是 `Mapped`，标记其旧文件延迟删除。
    pub fn swap_mapped_meta(
        &self,
        expected_ro_id: u64,
        expected_gen: u64,
        expected_metas: &Arc<crate::model::MetaStore>,
        expected_write_seq: u64,
        new_metas: Arc<crate::model::MetaStore>,
        release_dir_metas: bool,
    ) -> bool {
        let (old_store, old_meta_guard) = {
            let mut guard = self.data.write();
            if guard.calibrating
                || guard.generation != expected_gen
                || guard.store.ro_id() != expected_ro_id
                || !Arc::ptr_eq(&guard.store.metas, expected_metas)
                || guard.store.metas.write_seq() != expected_write_seq
            {
                return false;
            }
            let old_guard = guard.store.metas.mmap_guard_cloned();
            let next_store = guard
                .store
                .with_mapped_meta(new_metas, release_dir_metas);
            let old = std::mem::replace(&mut guard.store, Arc::new(next_store));
            (old, old_guard)
        };
        if let Some(g) = old_meta_guard {
            g.mark_delete_on_drop();
        }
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
    #[allow(dead_code)]
    pub fn restore(&self, store: IndexStore) -> bool {
        self.restore_with_config(store, 0)
    }

    /// 从快照恢复条目并同时记录其对应的配置指纹（同一把写锁内原子发布）。
    pub fn restore_with_config(&self, store: IndexStore, config_hash: u64) -> bool {
        let store = Arc::new(store);
        let mut guard = self.data.write();
        if !guard.store.is_empty() || guard.scanning || guard.calibrating || guard.generation != 0 {
            return false;
        }
        guard.meta_total = store.len();
        guard.config_hash = config_hash;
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

    /// store 与配置指纹必须原子发布：换代/恢复各自携带自己的 hash，旧代提交不能污染新代。
    #[test]
    fn store_config_hash_is_published_atomically_with_store() {
        let index = FileIndex::new();
        assert_eq!(index.store_config_hash(), 0);

        let g1 = index.begin_generation();
        assert!(index
            .commit_namespace_with_config(g1, make_store(&["/a"]), true, 111)
            .is_some());
        let (store, hash) = index.store_with_config_hash();
        assert_eq!(hash, 111);
        assert_eq!(store.len(), 1);

        // 旧代提交被拒绝时不得改动当前 store 的 hash。
        let g2 = index.begin_generation();
        assert!(index
            .commit_namespace_with_config(g1, make_store(&["/old"]), true, 999)
            .is_none());
        assert_eq!(index.store_config_hash(), 111);

        // 新一代提交在同一把写锁内更新 store 与 hash。
        assert!(index
            .commit_namespace_with_config(g2, make_store(&["/b", "/c"]), true, 222)
            .is_some());
        let (store2, hash2) = index.store_with_config_hash();
        assert_eq!(hash2, 222);
        assert_eq!(store2.len(), 2);

        // 恢复路径同样携带自己的配置指纹。
        let restored = FileIndex::new();
        assert!(restored.restore_with_config(make_store(&["/r"]), 333));
        assert_eq!(restored.store_config_hash(), 333);

        // 热切换为 Mapped 等价 store 时 hash 保持为同一配置。
        let metas = Arc::clone(&restored.current_store().metas);
        let mapped_like = make_store(&["/r"]);
        assert!(restored.swap_mapped_store(&metas, metas.write_seq(), restored.generation(), mapped_like));
        assert_eq!(restored.store_config_hash(), 333);
    }
}
