//! Clean-room Overlay incremental change layer for SnapFind.
//!
//! Tracks file additions/updates and deletions occurring after the latest `IndexStore`
//! snapshot was built, and prunes stale records by sequence number once a new
//! `IndexStore` generation is committed.

use crate::file_kind::classify_lower;
use crate::model::{split_parent_name, IndexStore};
use rustc_hash::FxHashMap;
use std::fs;

#[derive(Clone, Debug)]
pub struct OverlayEntry {
    pub path: String,
    pub name: String,
    pub name_lower: String,
    pub kind: u32,
    pub size: u64,
    pub mtime: i64,
    pub seq: u64,
}

#[derive(Default)]
pub struct Overlay {
    seq: u64,
    added: FxHashMap<String, OverlayEntry>,
    removed: FxHashMap<String, u64>,
    /// 已删除目录的前缀（带尾部 `/`），用于瞬间屏蔽被删文件夹下的全部子孙条目。
    removed_dirs: Vec<(String, u64)>,
}

impl Overlay {
    pub fn new() -> Self {
        Self::default()
    }

    #[inline]
    pub fn seq(&self) -> u64 {
        self.seq
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.added.is_empty() && self.removed.is_empty() && self.removed_dirs.is_empty()
    }

    #[inline]
    pub fn has_removed(&self) -> bool {
        !self.removed.is_empty() || !self.removed_dirs.is_empty()
    }

    pub fn record_added(
        &mut self,
        path: String,
        kind: u32,
        size: u64,
        mtime: i64,
    ) {
        self.seq += 1;
        let seq = self.seq;
        self.removed.remove(&path);
        if !self.removed_dirs.is_empty() {
            self.removed_dirs
                .retain(|(prefix, _)| !path.starts_with(prefix) && prefix.trim_end_matches('/') != path);
        }
        let (_, name_str) = split_parent_name(&path);
        let name = name_str.to_string();
        let name_lower = name.to_ascii_lowercase();
        self.added.insert(
            path.clone(),
            OverlayEntry {
                path,
                name,
                name_lower,
                kind,
                size,
                mtime,
                seq,
            },
        );
    }

    pub fn record_removed(&mut self, path: &str) {
        self.seq += 1;
        let seq = self.seq;
        self.added.remove(path);
        self.removed.insert(path.to_string(), seq);
    }

    /// 标记整个目录被删除：同时隐藏目录自身及其所有深层子孙路径。
    pub fn record_removed_dir(&mut self, dir_path: &str) {
        let clean = if dir_path.len() > 1 {
            dir_path.trim_end_matches(['/', '\\'])
        } else {
            dir_path
        };
        if clean.is_empty() {
            return;
        }
        self.seq += 1;
        let seq = self.seq;
        let prefix = if clean.ends_with('/') || clean.ends_with('\\') {
            clean.to_string()
        } else {
            format!("{clean}/")
        };
        self.added.retain(|k, _| k != clean && !k.starts_with(&prefix));
        self.removed.insert(clean.to_string(), seq);
        if let Some(existing) = self.removed_dirs.iter_mut().find(|(p, _)| p == &prefix) {
            existing.1 = seq;
        } else {
            self.removed_dirs.push((prefix, seq));
        }
    }

    #[inline]
    pub fn is_removed(&self, path: &str) -> bool {
        self.removed.contains_key(path)
            || (!self.removed_dirs.is_empty()
                && self.removed_dirs.iter().any(|(prefix, _)| path.starts_with(prefix)))
    }

    /// 供查询合并时读取当前所有新增/更新条目（同时可用于覆盖主索引中同路径旧条目）。
    pub fn added_entries(&self) -> impl Iterator<Item = &OverlayEntry> {
        self.added.values()
    }

    #[inline]
    pub fn is_overridden(&self, path: &str) -> bool {
        self.is_removed(path) || self.added.contains_key(path)
    }

    /// 供 Treemap 缓存构造时拷贝已删除路径集合（通常为空或极小）。
    pub fn snapshot_removed(&self) -> (rustc_hash::FxHashSet<String>, Vec<String>) {
        let exact = self.removed.keys().cloned().collect();
        let dirs = self.removed_dirs.iter().map(|(p, _)| p.clone()).collect();
        (exact, dirs)
    }

    /// 新一代 `IndexStore` 发布后调用，裁剪掉 `seq <= up_to_seq` 的旧变更，保留扫描期间的新变更。
    pub fn prune_before(&mut self, up_to_seq: u64) {
        self.added.retain(|_, e| e.seq > up_to_seq);
        self.removed.retain(|_, &mut s| s > up_to_seq);
        self.removed_dirs.retain(|(_, s)| *s > up_to_seq);
        self.added.shrink_to_fit();
        self.removed.shrink_to_fit();
        self.removed_dirs.shrink_to_fit();
    }

    /// 仅对单个目录执行局部 `readdir + metadata` 刷新，把与 `store` 的差异写入 `Overlay`。
    /// 返回是否有实质变化。
    pub fn refresh_dir(&mut self, dir_path: &str, store: &IndexStore) -> bool {
        let norm_dir = if dir_path.len() > 1 {
            dir_path.trim_end_matches(['/', '\\'])
        } else {
            dir_path
        };
        let Ok(read_dir) = fs::read_dir(norm_dir) else {
            return false;
        };

        let mut disk_items: FxHashMap<String, (String, u32, u64, i64)> = FxHashMap::default();
        for entry in read_dir.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.is_empty() {
                continue;
            }
            let full = crate::model::join_dir_name(norm_dir, &name);
            let Ok(meta) = fs::symlink_metadata(&full) else {
                continue;
            };
            let is_dir = meta.file_type().is_dir();
            let kind = if is_dir {
                crate::file_kind::KIND_FOLDER
            } else {
                classify_lower(&name.to_ascii_lowercase()) as u32
            };
            let size = if is_dir { 0 } else { meta.len() };
            let mtime = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .map_or(0, |d| d.as_secs() as i64);
            disk_items.insert(full, (name, kind, size, mtime));
        }

        let mut changed = false;

        // 1. 标记主索引中该目录下已从磁盘消失的条目
        if let Some(dir_id) = store.dir_id_of(norm_dir) {
            for &doc_id in store.docs_in_dir(dir_id) {
                let full = store.full_path(doc_id as usize);
                if !disk_items.contains_key(&full) && !self.is_removed(&full) {
                    self.record_removed(&full);
                    changed = true;
                }
            }
        }

        // 2. 标记此前在 Overlay.added 中但现在已从磁盘消失的条目
        let prefix = if norm_dir.ends_with('/') || norm_dir.ends_with('\\') {
            norm_dir.to_string()
        } else {
            format!("{norm_dir}/")
        };
        let stale_added: Vec<String> = self
            .added
            .keys()
            .filter(|p| {
                p.starts_with(&prefix)
                    && !p[prefix.len()..].contains('/')
                    && !disk_items.contains_key(*p)
            })
            .cloned()
            .collect();
        for p in stale_added {
            self.record_removed(&p);
            changed = true;
        }

        // 3. 记录新增或变更的磁盘条目
        for (full, (_name, kind, size, mtime)) in disk_items {
            let in_store = store.find_by_path(&full).and_then(|idx| {
                let (s, m) = store.metas[idx].load();
                Some((store.kind(idx), s, m))
            });
            let matches_store = in_store == Some((kind, size, mtime)) && !self.is_removed(&full);
            if !matches_store {
                let already_same_in_overlay = self.added.get(&full).is_some_and(|e| {
                    e.kind == kind && e.size == size && e.mtime == mtime
                });
                if !already_same_in_overlay {
                    self.record_added(full, kind, size, mtime);
                    changed = true;
                }
            }
        }

        changed
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::file_kind::KIND_DOCUMENT;
    use crate::model::IndexBuilder;

    #[test]
    fn overlay_add_remove_and_prune_by_seq() {
        let mut ov = Overlay::new();
        ov.record_added("/a/new.txt".to_string(), KIND_DOCUMENT, 42, 100);
        ov.record_removed("/a/old.txt");
        let seq_mid = ov.seq();
        assert!(!ov.is_empty());
        assert!(ov.is_removed("/a/old.txt"));

        // 模拟扫描期间新发生的变更
        ov.record_added("/a/during_scan.txt".to_string(), KIND_DOCUMENT, 99, 200);
        ov.prune_before(seq_mid);

        assert!(!ov.is_removed("/a/old.txt"));
        assert!(!ov.is_overridden("/a/new.txt"));
        assert!(ov.is_overridden("/a/during_scan.txt"));
    }

    #[test]
    fn refresh_dir_detects_added_and_deleted_files_on_disk() {
        let tmp = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("target/test-tmp")
            .join(format!("overlay_dir_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        let f_old = tmp.join("old.txt");
        let f_new = tmp.join("new.txt");
        fs::write(&f_old, b"hello").unwrap();

        let dir_str = tmp.to_string_lossy().into_owned();
        let mut b = IndexBuilder::with_capacity(1);
        b.push_path(&f_old.to_string_lossy(), KIND_DOCUMENT, 5, 100);
        let store = b.finish();

        // 磁盘上删除 old.txt，新增 new.txt
        fs::remove_file(&f_old).unwrap();
        fs::write(&f_new, b"world!").unwrap();

        let mut ov = Overlay::new();
        assert!(ov.refresh_dir(&dir_str, &store));
        assert!(ov.is_removed(&f_old.to_string_lossy()));
        assert!(ov.added_entries().any(|e| e.name == "new.txt"));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn overlay_remove_dir_hides_all_descendants_and_prunes() {
        let mut ov = Overlay::new();
        ov.record_added("/a/sub/added.txt".to_string(), KIND_DOCUMENT, 10, 100);
        ov.record_removed_dir("/a/sub");
        assert!(ov.is_removed("/a/sub"));
        assert!(ov.is_removed("/a/sub/deep/file.pdf"));
        assert!(!ov.is_removed("/a/sub2/file.pdf"));
        assert!(ov.added_entries().next().is_none());

        // 从回收站还原或重建同名子文件时，必须自动清除旧目录前缀屏蔽
        ov.record_added("/a/sub/restored.pdf".to_string(), KIND_DOCUMENT, 20, 200);
        assert!(!ov.is_removed("/a/sub/restored.pdf"));

        let seq = ov.seq();
        ov.prune_before(seq);
        assert!(ov.is_empty());
        assert!(!ov.is_removed("/a/sub/deep/file.pdf"));
    }
}
