use crate::model::{FileEntry, SearchHit};
use crate::query;
use parking_lot::RwLock;
use std::collections::HashMap;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::Arc;

/// 索引存储。
///
/// `list` 与 `seen_gen` 必须严格同长同序；`by_path` 的 key 与 `FileEntry.path`
/// 共享同一个 `Arc<str>`。这四个不变式只在本文件内被修改。
///
/// `generation` / `scanning` / `dirty` 与数据放在**同一把写锁**里，是并发正确性的关键：
/// 「换代」与「旧代提交删除」必须互斥，否则旧扫描会把新扫描刚写入的条目当成
/// 「本轮没见到」删光，并把 `scanning` 误置为 false。
struct IndexData {
    list: Vec<Arc<FileEntry>>,
    /// path → list 下标。key 与 `FileEntry.path` 共享同一个 `Arc<str>`，不重复存字符。
    by_path: HashMap<Arc<str>, usize>,
    /// 每条在最近一次扫描里被见到的代数。
    seen_gen: Vec<u64>,
    /// 当前生效的扫描代。只有 `gen == generation` 的任务才允许写索引、提交删除、结束扫描。
    generation: u64,
    scanning: bool,
    /// 本代是否发生过真实内容变化（新增/更新）。收尾时统一发布一次 revision。
    dirty: bool,
}

/// 一批 upsert 的结果，用于日志与验收。
#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
pub struct UpsertStat {
    pub added: usize,
    pub updated: usize,
    pub unchanged: usize,
}

impl UpsertStat {
    pub fn merge(&mut self, other: UpsertStat) {
        self.added += other.added;
        self.updated += other.updated;
        self.unchanged += other.unchanged;
    }
}

/// 索引状态快照：`scanning` / `count` / `revision` 来自同一把读锁，
/// 避免 `getStatus` 分别读四个字段得到混合时刻的状态。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct IndexSnapshot {
    pub scanning: bool,
    pub count: usize,
    pub revision: u32,
}

/// 纯内存索引：只负责条目存取、代际门禁与状态，查询逻辑交给 query 模块。
///
/// 扫描是**原地合并**的：扫描过程中索引始终可搜，条目数不会归零，列表不需要回顶。
/// 删除留到扫描收尾一次性提交，且提交必须在写锁内复核自己仍是当前代。
pub struct FileIndex {
    data: RwLock<IndexData>,
    /// 索引内容版本号：`u32` 与 JS number 直接对应，不做跨语言截断。
    /// 只在扫描收尾发布一次，纯重扫（内容完全一致）不推进。
    revision: AtomicU32,
}

impl FileIndex {
    pub fn new() -> Self {
        Self {
            data: RwLock::new(IndexData {
                list: Vec::new(),
                by_path: HashMap::new(),
                seen_gen: Vec::new(),
                generation: 0,
                scanning: false,
                dirty: false,
            }),
            revision: AtomicU32::new(0),
        }
    }

    pub fn len(&self) -> usize {
        self.data.read().list.len()
    }

    /// 仅供测试断言；生产路径的状态读取统一走 `snapshot()`，避免多个字段拼出混合时刻。
    #[cfg(test)]
    pub fn revision(&self) -> u32 {
        self.revision.load(Ordering::Relaxed)
    }

    fn bump_revision(&self) {
        self.revision.fetch_add(1, Ordering::Relaxed);
    }

    /// 与 `len` 配对（clippy 的 len_without_is_empty）。
    #[allow(dead_code)]
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// 一次性取齐状态，供 `getStatus` 使用。
    pub fn snapshot(&self) -> IndexSnapshot {
        let data = self.data.read();
        IndexSnapshot {
            scanning: data.scanning,
            count: data.list.len(),
            revision: self.revision.load(Ordering::Relaxed),
        }
    }

    /// 开启新一代扫描：在写锁内同时推进代数、置位 scanning。
    ///
    /// 因为与「旧代提交」共用同一把写锁，旧任务不可能在「检查通过」与「换代」
    /// 之间插入删除。返回值交给 ScanJob，之后所有写操作都带上它。
    pub fn begin_generation(&self) -> u64 {
        // 显式命名 guard：写锁的生命周期绑定到局部变量，不依赖临时值延长规则；
        // 拿到的仍是 &mut IndexData，字段级借用语义不变。
        let mut guard = self.data.write();
        let data: &mut IndexData = &mut guard;
        data.generation = data.generation.wrapping_add(1);
        data.scanning = true;
        // dirty 不清：上一代若被换代打断，它的真实变化仍需在下次成功收尾时发布。
        data.generation
    }

    /// 快速 stale 检查。只在批次/根目录边界调用，正确性由写锁内的代际门禁兜底。
    pub fn generation(&self) -> u64 {
        self.data.read().generation
    }

    /// 线程创建失败时复位 `scanning`，且只有当前代能复位，避免误清新扫描的状态。
    pub fn abort_generation(&self, gen: u64) {
        // 显式命名 guard：写锁的生命周期绑定到局部变量，不依赖临时值延长规则；
        // 拿到的仍是 &mut IndexData，字段级借用语义不变。
        let mut guard = self.data.write();
        let data: &mut IndexData = &mut guard;
        if gen == data.generation {
            data.scanning = false;
        }
    }

    /// 把一个批次的扫描结果合并进索引，并给每条打上当前扫描代数。
    ///
    /// 三态判定：不存在 → 新增；存在但 mtime/size/kind/name 有变 → 就地更新；
    /// 完全一致 → 只刷代数（绝大多数，也是增量相对全量省下的主要成本）。
    ///
    /// 旧代批次会被整批丢弃：它既不能污染新代的 `seen_gen`，也不能制造幽灵条目。
    pub fn upsert_batch(&self, batch: &mut Vec<FileEntry>, gen: u64) -> UpsertStat {
        let mut stat = UpsertStat::default();
        if batch.is_empty() {
            return stat;
        }
        // 显式命名 guard：写锁的生命周期绑定到局部变量，不依赖临时值延长规则；
        // 拿到的仍是 &mut IndexData，字段级借用语义不变。
        let mut guard = self.data.write();
        let data: &mut IndexData = &mut guard;
        if gen != data.generation {
            batch.clear();
            return stat;
        }
        for entry in batch.drain(..) {
            // 先 copied 出来，结束对 by_path 的借用，后面才能可变借用 list。
            let existing: Option<usize> = data.by_path.get(entry.path.as_ref()).copied();
            match existing {
                Some(idx) => {
                    data.seen_gen[idx] = gen;
                    let old: &FileEntry = data.list[idx].as_ref();
                    if old.mtime == entry.mtime
                        && old.size == entry.size
                        && old.kind == entry.kind
                        && old.name == entry.name
                    {
                        stat.unchanged += 1;
                    } else {
                        // 复用旧 path 的 Arc<str>：by_path 的 key 与新条目的 path
                        // 仍是同一份字符，共享不变式不因「更新」而破裂。
                        let mut fresh = entry;
                        fresh.path = Arc::clone(&data.list[idx].path);
                        data.list[idx] = Arc::new(fresh);
                        stat.updated += 1;
                    }
                }
                None => {
                    let idx = data.list.len();
                    data.by_path.insert(Arc::clone(&entry.path), idx);
                    data.list.push(Arc::new(entry));
                    data.seen_gen.push(gen);
                    stat.added += 1;
                }
            }
        }
        if stat.added > 0 || stat.updated > 0 {
            data.dirty = true;
        }
        stat
    }

    /// 扫描收尾：**代际复核 → 删除 → 复位 scanning → 发布 revision** 全在同一把写锁内。
    ///
    /// 返回 `None` 表示这一代已被更新的扫描取代，调用方必须放弃提交并直接退出；
    /// 它既不删任何条目，也不碰 `scanning`（否则会覆盖新扫描的 true）。
    pub fn commit_generation(&self, gen: u64) -> Option<usize> {
        // 显式命名 guard：写锁的生命周期绑定到局部变量，不依赖临时值延长规则；
        // 拿到的仍是 &mut IndexData，字段级借用语义不变。
        let mut guard = self.data.write();
        let data: &mut IndexData = &mut guard;
        if gen != data.generation {
            return None;
        }
        let removed = retain_seen_locked(data, gen);
        data.scanning = false;
        if data.dirty || removed > 0 {
            data.dirty = false;
            self.bump_revision();
        }
        Some(removed)
    }

    /// 查询：读锁内只 clone 一层 `Arc`（O(n) 原子增，不复制 String），
    /// 出锁后再做匹配，避免扫描线程被一次查询长时间挡在写锁外。
    pub fn search(&self, query: &str, type_mask: u32, limit: usize) -> Vec<SearchHit> {
        let snapshot: Vec<Arc<FileEntry>> = self.data.read().list.clone();
        query::search(&snapshot, query, type_mask, limit)
    }

    #[cfg(test)]
    pub fn paths(&self) -> Vec<String> {
        self.data
            .read()
            .list
            .iter()
            .map(|e| e.path.to_string())
            .collect()
    }
}

/// 删除本轮没见到的条目，返回删除数量。调用方必须已持有写锁并通过代际复核。
///
/// 从后往前删：`i` 之后的元素都已检查过且都存活，所以 `swap_remove` 搬过来的
/// 必定是存活元素，不会漏删；只需修正被搬移那条在 `by_path` 里的下标。
fn retain_seen_locked(data: &mut IndexData, gen: u64) -> usize {
    let before = data.list.len();
    let mut i = data.list.len();
    while i > 0 {
        i -= 1;
        if data.seen_gen[i] == gen {
            continue;
        }
        let removed: Arc<FileEntry> = data.list.swap_remove(i);
        data.seen_gen.swap_remove(i);
        data.by_path.remove(removed.path.as_ref());
        // swap_remove 把末尾元素搬到了 i，它的 by_path 下标要跟着改。
        if i < data.list.len() {
            data.by_path.insert(Arc::clone(&data.list[i].path), i);
        }
    }
    before - data.list.len()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc as StdArc, Barrier};
    use std::thread;

    fn entry(path: &str, mtime: i64) -> FileEntry {
        let name = path.rsplit('/').next().unwrap_or(path).to_string();
        FileEntry {
            name_lower: name.to_ascii_lowercase(),
            name,
            path: Arc::from(path),
            kind: 1,
            size: 0,
            mtime,
        }
    }

    fn batch(paths: &[&str], mtime: i64) -> Vec<FileEntry> {
        paths.iter().map(|p| entry(p, mtime)).collect()
    }

    /// 开一代并塞入一批，返回代数。
    fn seed(index: &FileIndex, paths: &[&str]) -> u64 {
        let gen = index.begin_generation();
        index.upsert_batch(&mut batch(paths, 100), gen);
        gen
    }

    #[test]
    fn first_scan_is_all_added() {
        let index = FileIndex::new();
        let gen = index.begin_generation();
        let stat = index.upsert_batch(&mut batch(&["/a", "/b", "/c"], 100), gen);
        assert_eq!(
            stat,
            UpsertStat {
                added: 3,
                updated: 0,
                unchanged: 0
            }
        );
        assert_eq!(index.len(), 3);
        assert_eq!(index.commit_generation(gen), Some(0));
    }

    #[test]
    fn rescan_with_same_content_is_all_unchanged() {
        let index = FileIndex::new();
        let g1 = seed(&index, &["/a", "/b"]);
        assert_eq!(index.commit_generation(g1), Some(0));
        let rev = index.revision();

        let g2 = index.begin_generation();
        let stat = index.upsert_batch(&mut batch(&["/a", "/b"], 100), g2);
        assert_eq!(
            stat,
            UpsertStat {
                added: 0,
                updated: 0,
                unchanged: 2
            }
        );
        assert_eq!(index.commit_generation(g2), Some(0));
        assert_eq!(index.len(), 2);
        assert_eq!(index.revision(), rev, "纯重扫不该推进版本号");
    }

    #[test]
    fn changed_mtime_is_updated_not_added() {
        let index = FileIndex::new();
        let g1 = seed(&index, &["/a"]);
        assert_eq!(index.commit_generation(g1), Some(0));

        let g2 = index.begin_generation();
        let stat = index.upsert_batch(&mut batch(&["/a"], 200), g2);
        assert_eq!(
            stat,
            UpsertStat {
                added: 0,
                updated: 1,
                unchanged: 0
            }
        );
        assert_eq!(index.len(), 1);
    }

    #[test]
    fn new_file_is_added_and_index_never_drops_to_zero() {
        let index = FileIndex::new();
        let g1 = seed(&index, &["/a", "/b"]);
        assert_eq!(index.commit_generation(g1), Some(0));

        let g2 = index.begin_generation();
        let stat = index.upsert_batch(&mut batch(&["/a", "/b", "/c"], 100), g2);
        assert_eq!(stat.added, 1);
        assert_eq!(index.len(), 3);
        assert_eq!(index.commit_generation(g2), Some(0));
    }

    #[test]
    fn missing_entry_is_removed_on_commit() {
        let index = FileIndex::new();
        let g1 = seed(&index, &["/a", "/b", "/c"]);
        assert_eq!(index.commit_generation(g1), Some(0));

        let g2 = index.begin_generation();
        index.upsert_batch(&mut batch(&["/a", "/c"], 100), g2);
        assert_eq!(index.len(), 3, "收尾前不能删");
        assert_eq!(index.commit_generation(g2), Some(1));
        let mut paths = index.paths();
        paths.sort();
        assert_eq!(paths, vec!["/a", "/c"]);
    }

    /// 删中间元素会触发 swap_remove 搬移，必须同时修正 by_path。
    #[test]
    fn swap_remove_keeps_by_path_consistent() {
        let index = FileIndex::new();
        let g1 = seed(&index, &["/a", "/b", "/c", "/d", "/e"]);
        assert_eq!(index.commit_generation(g1), Some(0));

        let g2 = index.begin_generation();
        index.upsert_batch(&mut batch(&["/a", "/c", "/e"], 100), g2);
        assert_eq!(index.commit_generation(g2), Some(2));

        let mut paths = index.paths();
        paths.sort();
        assert_eq!(paths, vec!["/a", "/c", "/e"]);

        let g3 = index.begin_generation();
        let stat = index.upsert_batch(&mut batch(&["/a", "/c", "/e"], 100), g3);
        assert_eq!(
            stat,
            UpsertStat {
                added: 0,
                updated: 0,
                unchanged: 3
            },
            "by_path 下标若没修正，这里会出现重复新增"
        );
        assert_eq!(index.len(), 3);
    }

    #[test]
    fn commit_on_empty_index_is_noop() {
        let index = FileIndex::new();
        let gen = index.begin_generation();
        assert_eq!(index.commit_generation(gen), Some(0));
        assert_eq!(index.len(), 0);
    }

    #[test]
    fn stats_accumulate_across_batches() {
        let index = FileIndex::new();
        let gen = index.begin_generation();
        let mut total = UpsertStat::default();
        total.merge(index.upsert_batch(&mut batch(&["/a", "/b"], 100), gen));
        total.merge(index.upsert_batch(&mut batch(&["/b", "/c"], 200), gen));
        assert_eq!(
            total,
            UpsertStat {
                added: 3,
                updated: 1,
                unchanged: 0
            }
        );
    }

    #[test]
    fn revision_is_published_once_at_commit_not_per_batch() {
        let index = FileIndex::new();
        let gen = index.begin_generation();
        assert_eq!(index.revision(), 0);
        index.upsert_batch(&mut batch(&["/a"], 100), gen);
        index.upsert_batch(&mut batch(&["/b"], 100), gen);
        assert_eq!(index.revision(), 0, "扫描过程中不逐批推进版本号");
        assert_eq!(index.commit_generation(gen), Some(0));
        assert_eq!(index.revision(), 1, "收尾统一发布一次");
    }

    /// 改名 = 删一条 + 加一条，条目数回到原值；只看 count 的轮询会漏掉这次变化。
    #[test]
    fn rename_advances_revision_even_when_count_is_unchanged() {
        let index = FileIndex::new();
        let g1 = seed(&index, &["/a"]);
        assert_eq!(index.commit_generation(g1), Some(0));
        let before_count = index.len();
        let before_revision = index.revision();

        let g2 = index.begin_generation();
        index.upsert_batch(&mut batch(&["/b"], 100), g2);
        assert_eq!(index.commit_generation(g2), Some(1));

        assert_eq!(index.len(), before_count);
        assert!(
            index.revision() > before_revision,
            "条目数不变但内容变了，版本号必须推进"
        );
        assert_eq!(index.paths(), vec!["/b"]);
    }

    /// A1 回归：用 Barrier 确定性地复现「旧扫描通过 stale 检查后被换代」。
    /// 旧代提交必须被拒绝，且不能删掉新代刚写入的条目、不能清掉 scanning。
    #[test]
    fn stale_generation_cannot_delete_newer_entries() {
        let index = StdArc::new(FileIndex::new());
        let barrier = StdArc::new(Barrier::new(2));
        let g1 = index.begin_generation();
        index.upsert_batch(&mut batch(&["/a", "/b"], 100), g1);

        let old_index = StdArc::clone(&index);
        let old_barrier = StdArc::clone(&barrier);
        let old_scan = thread::spawn(move || {
            old_barrier.wait(); // 等新代完成换代与写入
            old_index.commit_generation(g1)
        });

        let g2 = index.begin_generation();
        index.upsert_batch(&mut batch(&["/a", "/c"], 100), g2);
        barrier.wait(); // 放行旧扫描

        assert_eq!(old_scan.join().unwrap(), None, "旧代提交必须被拒绝");
        assert!(
            index.snapshot().scanning,
            "新代仍在扫描，scanning 不能被旧代清掉"
        );

        // 新代正常收尾：/b 是本轮没见到的，应删；/a /c 保留。
        assert_eq!(index.commit_generation(g2), Some(1));
        let mut paths = index.paths();
        paths.sort();
        assert_eq!(paths, vec!["/a", "/c"]);
        assert!(!index.snapshot().scanning);
    }

    /// 旧代批次必须整批丢弃，不能把新代条目的 seen_gen 回写成旧代数。
    #[test]
    fn stale_upsert_is_dropped() {
        let index = FileIndex::new();
        let g1 = index.begin_generation();
        index.upsert_batch(&mut batch(&["/a"], 100), g1);

        let g2 = index.begin_generation();
        index.upsert_batch(&mut batch(&["/a"], 200), g2);
        let mut stale = batch(&["/b"], 300);
        let stat = index.upsert_batch(&mut stale, g1);
        assert_eq!(stat, UpsertStat::default());
        assert!(stale.is_empty(), "旧代批次应被清空，不能留给调用方重复提交");
        assert_eq!(index.len(), 1);
        assert_eq!(index.commit_generation(g2), Some(0), "/a 不能被回写成旧代");
        assert_eq!(index.paths(), vec!["/a"]);
    }

    #[test]
    fn abort_generation_clears_scanning_only_for_current_gen() {
        let index = FileIndex::new();
        let g1 = index.begin_generation();
        let g2 = index.begin_generation();
        assert!(index.snapshot().scanning);

        index.abort_generation(g1);
        assert!(index.snapshot().scanning, "旧代不能清掉新代的 scanning");

        index.abort_generation(g2);
        assert!(!index.snapshot().scanning);
    }

    #[test]
    fn snapshot_is_internally_consistent() {
        let index = FileIndex::new();
        let gen = index.begin_generation();
        index.upsert_batch(&mut batch(&["/a", "/b"], 100), gen);
        let mid = index.snapshot();
        assert!(mid.scanning);
        assert_eq!(mid.count, 2);
        assert_eq!(index.commit_generation(gen), Some(0));
        let done = index.snapshot();
        assert!(!done.scanning);
        assert_eq!(done.count, 2);
        assert!(done.revision > mid.revision);
    }
}
