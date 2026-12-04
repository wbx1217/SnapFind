/// 搜索引擎内部的纯数据模型，与 NAPI 层的 DTO 分离。
#[derive(Clone, Debug)]
pub struct FileEntry {
    pub name: String,
    pub path: String,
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

#[derive(Clone, Debug)]
pub struct SearchHit {
    pub entry: FileEntry,
    pub ranges: Vec<MatchRange>,
}
