use std::sync::Arc;

/// 搜索引擎内部的纯数据模型，与 NAPI 层的 DTO 分离。
#[derive(Clone, Debug)]
pub struct FileEntry {
    pub name: String,
    /// 与索引的 by_path 表共享同一份字符（`Arc` 只加引用计数）。
    ///
    /// 10 万条时若各存一份 String，光路径就多出约 12MB 冗余；
    /// 而 `Arc<str>: Borrow<str>` 保证 `HashMap::get(&str)` 仍然零分配。
    pub path: Arc<str>,
    pub name_lower: String,
    pub kind: u32,
    pub size: u64,
    pub mtime: i64,
}

/// 高亮区间使用 UTF-16 码元索引，与 ArkTS 的 String.slice 语义一致。
#[derive(Clone, Debug)]
pub struct MatchRange {
    pub start: usize,
    pub end: usize,
}

/// 命中条目用 `Arc` 承载：`FileIndex::search` 只在读锁内 clone 一层 Arc，
/// 出锁后再做匹配，避免扫描线程被一次查询长时间挡在写锁外（B1）。
#[derive(Clone, Debug)]
pub struct SearchHit {
    pub entry: Arc<FileEntry>,
    pub ranges: Vec<MatchRange>,
}
