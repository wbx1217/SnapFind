use std::sync::atomic::{AtomicI64, AtomicU64, Ordering};
use std::sync::Arc;

/// 元数据格：`size` / `mtime` 用原子量承载，使水合可以「锁外 stat、无锁写」。
///
/// 为什么不是普通字段：水合流程是
/// 1. 读锁内克隆 `Vec<Arc<FileEntry>>`（微秒级），立即释放；
/// 2. 锁外逐条 `symlink_metadata`（32 条约 4.4ms，**不持任何锁**）；
/// 3. 回写 `size` / `mtime`。
///
/// 第 3 步若需要写锁，扫描期间每一次视口水合都会阻塞搜索。用原子量则零竞争。
/// 实测按 size 排序时 `select_nth_unstable_by` 的约 2×n 次 Relaxed load
/// 只花 0.2~0.4ms，代价可忽略。
#[derive(Debug)]
pub struct MetaCell {
    size: AtomicU64,
    mtime: AtomicI64,
    /// 最后一次成功 stat 所属的扫描代。
    ///
    /// 判断规则是 `verified_gen == 当前代`：换代时只要 generation 递增，
    /// 所有条目就**自动**退回「未确认」，无需遍历清零，O(1) 完成全量失效。
    verified_gen: AtomicU64,
}

impl MetaCell {
    /// 新建。`verified_gen = 0` 表示从未确认过（快照恢复的条目也走这里）。
    pub fn new(size: u64, mtime: i64) -> Self {
        Self {
            size: AtomicU64::new(size),
            mtime: AtomicI64::new(mtime),
            verified_gen: AtomicU64::new(0),
        }
    }

    /// 无锁写入。先写载荷（Relaxed），最后用 Release 写 `verified_gen`，
    /// 保证读者看到「已确认」时一定也看到配套的 size/mtime。
    pub fn store(&self, size: u64, mtime: i64, gen: u64) {
        self.size.store(size, Ordering::Relaxed);
        self.mtime.store(mtime, Ordering::Relaxed);
        self.verified_gen.store(gen, Ordering::Release);
    }

    /// 标记「本轮已尝试过，但 stat 失败」（文件已删、权限不足等）。
    ///
    /// 仍然推进 `verified_gen`：否则这条会永远留在「未确认」集合里，
    /// 后台每轮都被重新取出重试，进度也永远到不了 100%。
    /// 值保持不变（不强塞 0），UI 继续显示上次已知的大小。
    pub fn mark_failed(&self, gen: u64) {
        self.verified_gen.store(gen, Ordering::Release);
    }

    /// 无锁读取一对值。排序/展示用，不关心确认状态。
    #[inline]
    pub fn load(&self) -> (u64, i64) {
        (
            self.size.load(Ordering::Relaxed),
            self.mtime.load(Ordering::Relaxed),
        )
    }

    /// 该条在本代是否已被 stat 确认过。
    #[inline]
    pub fn is_verified(&self, gen: u64) -> bool {
        self.verified_gen.load(Ordering::Acquire) == gen && gen > 0
    }
}

/// 搜索引擎内部的纯数据模型，与 NAPI 层的 DTO 分离。
#[derive(Debug)]
pub struct FileEntry {
    pub name: String,
    /// 与索引的 by_path 表共享同一份字符（`Arc` 只加引用计数）。
    ///
    /// 10 万条时若各存一份 String，光路径就多出约 12MB 冗余；
    /// 而 `Arc<str>: Borrow<str>` 保证 `HashMap::get(&str)` 仍然零分配。
    pub path: Arc<str>,
    /// ASCII 小写化，字节长度与 `name` **严格相同**，这是高亮偏移能精确映射的前提。
    ///
    /// 不要改成 Unicode `to_lowercase()`：实测 `İ`(U+0130) 会从 2 字节变 3 字节，
    /// 让匹配到的字节偏移与原始文件名错位，高亮整段画歪。中文无大小写，该分支走不到。
    pub name_lower: String,
    pub kind: u32,
    pub meta: MetaCell,
}

impl FileEntry {
    pub fn new(name: String, path: Arc<str>, name_lower: String, kind: u32) -> Self {
        Self {
            name,
            path,
            name_lower,
            kind,
            meta: MetaCell::new(0, 0),
        }
    }

    /// 从已有元数据构造。
    ///
    /// 目前只有测试与 `engine::test_entry` 用：生产路径的条目都从 `new()` 起步
    /// （零元数据），再在水合阶段填入。保留它是因为测试需要构造「已确认」的条目。
    #[cfg(test)]
    pub fn with_meta(
        name: String,
        path: Arc<str>,
        name_lower: String,
        kind: u32,
        size: u64,
        mtime: i64,
    ) -> Self {
        Self {
            name,
            path,
            name_lower,
            kind,
            meta: MetaCell::new(size, mtime),
        }
    }
}

/// 高亮区间使用 UTF-16 码元索引，与 ArkTS 的 String.slice 语义一致。
#[derive(Clone, Debug)]
pub struct MatchRange {
    pub start: usize,
    pub end: usize,
}

/// 命中条目用 `Arc` 承载：`FileIndex::search` 只在读锁内 clone 一层 Arc，
/// 出锁后再做匹配，避免扫描线程被一次查询长时间占住写锁。
#[derive(Clone, Debug)]
pub struct SearchHit {
    pub entry: Arc<FileEntry>,
    pub ranges: Vec<MatchRange>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn verified_is_bound_to_generation() {
        let cell = MetaCell::new(1, 2);
        assert!(!cell.is_verified(1), "从未 stat 过，任何代都不算已确认");

        cell.store(100, 200, 3);
        assert!(cell.is_verified(3));
        assert!(!cell.is_verified(4), "换代后自动失效，无需遍历清零");
        assert_eq!(cell.load(), (100, 200));
    }

    #[test]
    fn gen_zero_never_counts_as_verified() {
        // gen=0 是「尚未开始任何扫描」的哨兵，不能让它把条目误判成已确认。
        let cell = MetaCell::new(0, 0);
        cell.store(1, 1, 0);
        assert!(!cell.is_verified(0));
    }

    /// stat 失败也必须推进代际，否则进度永远到不了 100%、每轮都重试同一条。
    #[test]
    fn mark_failed_advances_generation_but_keeps_value() {
        let cell = MetaCell::new(1234, 999);
        assert!(!cell.is_verified(7));

        cell.mark_failed(7);
        assert!(cell.is_verified(7), "失败也算本轮处理过");
        assert_eq!(cell.load(), (1234, 999), "失败不清空已有的值");
        assert!(!cell.is_verified(8), "换代后仍需重新确认");
    }
}
