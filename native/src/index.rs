use crate::model::{FileEntry, SearchHit};
use crate::query;
use parking_lot::RwLock;

/// 纯内存索引：只负责条目存取，查询逻辑交给 query 模块。
pub struct FileIndex {
    entries: RwLock<Vec<FileEntry>>,
}

impl FileIndex {
    pub fn new() -> Self {
        Self {
            entries: RwLock::new(Vec::new()),
        }
    }

    pub fn clear(&self) {
        self.entries.write().clear();
    }

    pub fn append(&self, batch: &mut Vec<FileEntry>) {
        if !batch.is_empty() {
            self.entries.write().extend(batch.drain(..));
        }
    }

    pub fn len(&self) -> usize {
        self.entries.read().len()
    }

    pub fn search(&self, query: &str, type_mask: u32, limit: usize) -> Vec<SearchHit> {
        let entries = self.entries.read();
        query::search(&entries, query, type_mask, limit)
    }

    #[cfg(test)]
    pub fn replace(&self, entries: Vec<FileEntry>) {
        *self.entries.write() = entries;
    }
}
