//! Clean-room Overlay incremental change layer for SnapFind.
//!
//! Tracks file additions/updates and deletions occurring after the latest `IndexStore`
//! snapshot was built, and prunes stale records by sequence number once a new
//! `IndexStore` generation is committed.
//!
//! Semantics (P1-04):
//! - `record_removed_dir` tombstones a directory prefix; every unadded descendant is hidden.
//! - `record_added` NEVER clears a directory tombstone. An exact added path overrides the
//!   tombstone for that path only, so recreating a directory makes the new directory/new
//!   children visible while old unadded descendants stay hidden.

use crate::file_kind::{classify_lower, KIND_FOLDER};
use crate::model::{join_dir_name, split_parent_name, IndexStore};
use rustc_hash::{FxHashMap, FxHashSet};
use std::fs;

// P2-5：配置过滤策略放在 scanner 模块，供 refreshDir 与失败子树 graft 共用（避免模块循环依赖）。
pub use crate::scanner::RefreshPolicy;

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

/// 规范化待比较的目录路径：去掉尾部分隔符，但保留根 `/`。
#[inline]
pub(crate) fn normalize_dir_path(path: &str) -> &str {
    let trimmed = path.trim_end_matches(['/', '\\']);
    if trimmed.is_empty() && path.starts_with('/') {
        "/"
    } else {
        trimmed
    }
}

/// `path` 是否位于 `dir` 之下（严格后代，不含 `dir` 自身）。
#[inline]
pub(crate) fn is_descendant_path(path: &str, dir: &str) -> bool {
    if dir == "/" {
        return path.len() > 1 && path.starts_with('/');
    }
    path.len() > dir.len()
        && path.starts_with(dir)
        && matches!(path.as_bytes()[dir.len()], b'/' | b'\\')
}

/// 零分配判断 `path` 的祖先目录是否命中 `is_dir_removed`（不含 `path` 自身）。
#[inline]
fn has_removed_ancestor(path: &str, is_dir_removed: impl Fn(&str) -> bool) -> bool {
    let mut cursor = path;
    loop {
        match cursor.rfind(['/', '\\']) {
            Some(0) => return is_dir_removed("/"),
            Some(idx) => {
                cursor = &cursor[..idx];
                if is_dir_removed(cursor) {
                    return true;
                }
            }
            None => return false,
        }
    }
}

/// 零分配拼接 `dir + sep + name`（与 `model::join_dir_name` 完全一致）。
/// 常见路径（<= 512 字节）走栈缓冲，不分配 `String`；超长路径回退到堆拼接。
#[inline]
fn with_joined_path<R>(dir: &str, name: &str, f: impl FnOnce(&str) -> R) -> R {
    let sep = if dir.is_empty() || dir.ends_with('/') || dir.ends_with('\\') {
        0u8
    } else if dir.contains('\\') {
        b'\\'
    } else {
        b'/'
    };
    let total = dir.len() + usize::from(sep != 0) + name.len();
    if total <= 512 {
        let mut buf = [0u8; 512];
        buf[..dir.len()].copy_from_slice(dir.as_bytes());
        let mut pos = dir.len();
        if sep != 0 {
            buf[pos] = sep;
            pos += 1;
        }
        buf[pos..pos + name.len()].copy_from_slice(name.as_bytes());
        // SAFETY: `dir` 与 `name` 均为合法 UTF-8，分隔符为 ASCII，拼接结果仍是合法 UTF-8。
        let joined = unsafe { std::str::from_utf8_unchecked(&buf[..total]) };
        f(joined)
    } else {
        let joined = join_dir_name(dir, name);
        f(&joined)
    }
}

#[inline]
fn mtime_secs(meta: &fs::Metadata) -> i64 {
    meta.modified()
        .ok()
        .map(|t| match t.duration_since(std::time::UNIX_EPOCH) {
            Ok(d) => d.as_secs() as i64,
            Err(e) => -(e.duration().as_secs() as i64),
        })
        .unwrap_or(0)
}

#[derive(Default)]
pub struct Overlay {
    seq: u64,
    added: FxHashMap<String, OverlayEntry>,
    removed: FxHashMap<String, u64>,
    /// 已删除目录的前缀集合，键为规范化后的目录路径（无尾部 `/`）。
    /// 用哈希集合 + 祖先链查找（O(路径深度)）替代旧的线性前缀扫描（P2-40）。
    removed_dirs: FxHashMap<String, u64>,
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
    #[allow(dead_code)]
    pub fn has_removed(&self) -> bool {
        !self.removed.is_empty() || !self.removed_dirs.is_empty()
    }

    /// Overlay 当前累积的条目总数（新增 + 删除 + 目录 tombstone），供 V6 探针上限压实判定。
    #[inline]
    pub fn total_len(&self) -> usize {
        self.added.len() + self.removed.len() + self.removed_dirs.len()
    }

    /// 清空全部增量状态（显式清空全部扫描范围时使用）。`seq` 保持单调递增，
    /// 避免旧扫描回调的 `prune_before(old_seq)` 误伤随后产生的新增量。
    pub fn clear(&mut self) {
        self.seq = self.seq.wrapping_add(1);
        self.added.clear();
        self.removed.clear();
        self.removed_dirs.clear();
        self.added.shrink_to_fit();
        self.removed.shrink_to_fit();
        self.removed_dirs.shrink_to_fit();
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
        // 重要（P1-04）：绝不清除 `removed_dirs`。祖先目录 tombstone 继续屏蔽
        // 旧子孙；本路径作为精确 added 覆盖点由 `is_removed` 单独放行。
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
        let clean = normalize_dir_path(dir_path);
        if clean.is_empty() {
            return;
        }
        self.seq += 1;
        let seq = self.seq;
        self.added
            .retain(|k, _| k != clean && !is_descendant_path(k, clean));
        self.removed.insert(clean.to_string(), seq);
        self.removed_dirs.insert(clean.to_string(), seq);
    }

    /// 路径是否被 Overlay 隐藏。精确 added 路径永远优先于任何 tombstone（P1-04）。
    #[inline]
    pub fn is_removed(&self, path: &str) -> bool {
        if self.added.contains_key(path) {
            return false;
        }
        self.removed_exact_or_ancestor(path)
    }

    #[inline]
    fn removed_exact_or_ancestor(&self, path: &str) -> bool {
        if self.removed.contains_key(path) || self.removed_dirs.contains_key(path) {
            return true;
        }
        if self.removed_dirs.is_empty() {
            return false;
        }
        has_removed_ancestor(path, |d| self.removed_dirs.contains_key(d))
    }

    /// 供查询合并时读取当前所有新增/更新条目（同时可用于覆盖主索引中同路径旧条目）。
    pub fn added_entries(&self) -> impl Iterator<Item = &OverlayEntry> {
        self.added.values()
    }

    #[inline]
    #[allow(dead_code)]
    pub fn is_overridden(&self, path: &str) -> bool {
        self.is_removed(path) || self.added.contains_key(path)
    }

    /// 零分配热路径版本（P2-40）：判断主索引第 `idx` 条是否被 Overlay 覆盖。
    ///
    /// 与 `is_overridden(&store.full_path(idx))` 语义完全等价：
    /// - 精确 added 条目（覆盖主索引旧 value / 覆盖 tombstone）；
    /// - 精确 removed 条目；
    /// - 父目录或其任意祖先位于 `removed_dirs`（文件位于被删除目录前缀之下）。
    ///
    /// 常见路径（<= 512 字节）使用栈缓冲拼接，不做任何堆分配；`removed_dirs`
    /// 使用哈希表祖先链查找，复杂度 O(路径深度)，不再线性扫描全部被删目录。
    pub fn is_overridden_entry(&self, store: &IndexStore, idx: usize) -> bool {
        if self.is_empty() {
            return false;
        }
        let Some(entry) = store.entries.get(idx) else {
            return false;
        };
        let dir = store.dir_path(entry.parent_id);
        let name = store.name(idx);
        with_joined_path(dir, name, |full| {
            if self.added.contains_key(full) {
                return true;
            }
            if self.removed.contains_key(full) {
                return true;
            }
            if self.removed_dirs.is_empty() {
                return false;
            }
            self.removed_dirs.contains_key(dir)
                || has_removed_ancestor(dir, |d| self.removed_dirs.contains_key(d))
        })
    }

    /// 生成 Treemap 构建用的只读快照（added 条目 + tombstone 集合）。
    pub fn filter_snapshot(&self) -> OverlaySnapshot {
        let mut added = Vec::with_capacity(self.added.len());
        let mut added_paths = FxHashSet::default();
        added_paths.reserve(self.added.len());
        for entry in self.added.values() {
            added_paths.insert(entry.path.clone());
            added.push(entry.clone());
        }
        let mut exact_removed = FxHashSet::default();
        exact_removed.reserve(self.removed.len());
        for path in self.removed.keys() {
            if !self.added.contains_key(path) {
                exact_removed.insert(path.clone());
            }
        }
        let mut removed_dirs = FxHashSet::default();
        removed_dirs.reserve(self.removed_dirs.len());
        for path in self.removed_dirs.keys() {
            removed_dirs.insert(path.clone());
        }
        OverlaySnapshot {
            added,
            added_paths,
            exact_removed,
            removed_dirs,
        }
    }

    /// 新一代 `IndexStore` 发布后调用，裁剪掉 `seq <= up_to_seq` 的旧变更，保留扫描期间的新变更。
    pub fn prune_before(&mut self, up_to_seq: u64) {
        self.added.retain(|_, e| e.seq > up_to_seq);
        self.removed.retain(|_, &mut s| s > up_to_seq);
        self.removed_dirs.retain(|_, &mut s| s > up_to_seq);
        self.added.shrink_to_fit();
        self.removed.shrink_to_fit();
        self.removed_dirs.shrink_to_fit();
    }

    /// 仅对单个目录执行局部 `readdir + metadata` 刷新，把与 `store` 的差异写入 `Overlay`。
    ///
    /// `policy` 必须来自当前 `EngineConfig`（roots / excludeNames / excludePaths）：
    /// - 不在任何授权根内、或被隐藏/排除的目录与条目一律不写入 Overlay（P1-02）；
    /// - 非 UTF-8 文件名直接跳过，绝不 `to_string_lossy` 生成假路径；
    /// - `read_dir` 返回 `NotFound` 时把整个目录子树记为删除；
    /// - 其它 `read_dir` 失败（权限/IO）保持原语义：不改状态、返回 `false`，绝不当成删除。
    ///
    /// 返回是否有实质变化。
    pub fn refresh_dir(&mut self, dir_path: &str, store: &IndexStore, policy: &RefreshPolicy) -> bool {
        let norm_dir = normalize_dir_path(dir_path);
        if norm_dir.is_empty() && !dir_path.starts_with('/') {
            return false;
        }
        if !policy.allows_dir(norm_dir) {
            return false;
        }

        let rd = match fs::read_dir(norm_dir) {
            Ok(rd) => rd,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                // 目录整体消失：隐藏子树（旧代码只 return false，永远清不掉）。
                let had_added = self
                    .added
                    .keys()
                    .any(|k| k == norm_dir || is_descendant_path(k, norm_dir));
                let was_removed = self.is_removed(norm_dir);
                self.record_removed_dir(norm_dir);
                return !was_removed || had_added;
            }
            Err(_) => return false,
        };

        let mut disk_items: FxHashMap<String, (String, u32, u64, i64)> = FxHashMap::default();
        let mut failed_names: FxHashSet<String> = FxHashSet::default();
        let mut scan_complete = true;
        for entry_res in rd {
            let entry = match entry_res {
                Ok(entry) => entry,
                Err(_) => {
                    // readdir 迭代错误：不知道是哪个名字，本轮绝不能做任何删除推断（P2-3）。
                    scan_complete = false;
                    continue;
                }
            };
            let os_name = entry.file_name();
            let Some(name) = os_name.to_str() else {
                // 非 UTF-8 名字：跳过，绝不生成 U+FFFD 假路径（扫描器同样不索引）。
                continue;
            };
            if name.is_empty() {
                continue;
            }
            if !policy.allows_entry_basic(norm_dir, name) {
                continue;
            }
            let is_dir_hint = match entry.file_type() {
                Ok(ft) => ft.is_dir(),
                Err(_) => {
                    // 名字已知但类型读取失败：记入失败集合，不参与删除推断（P2-3）。
                    failed_names.insert(name.to_string());
                    continue;
                }
            };
            let full = join_dir_name(norm_dir, name);
            let meta = match fs::symlink_metadata(&full) {
                Ok(meta) => meta,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                    // 条目在 readdir 与 stat 之间确实消失：交给后续按“磁盘不存在”处理。
                    continue;
                }
                Err(_) => {
                    // EACCES/EIO 等错误：不得把主索引旧条目误判为已删除（P2-3）。
                    failed_names.insert(name.to_string());
                    continue;
                }
            };
            let is_dir = meta.file_type().is_dir();
            if is_dir != is_dir_hint && !policy.allows_entry(norm_dir, name, is_dir) {
                continue;
            }
            if is_dir && !policy.allows_entry(norm_dir, name, true) {
                continue;
            }
            let kind = if is_dir {
                KIND_FOLDER
            } else {
                classify_lower(&name.to_ascii_lowercase()) as u32
            };
            let size = if is_dir { 0 } else { meta.len() };
            let mtime = mtime_secs(&meta);
            disk_items.insert(full, (name.to_string(), kind, size, mtime));
        }

        self.apply_refresh(norm_dir, store, &disk_items, &failed_names, scan_complete)
    }

    /// 把一次目录 readdir 的结果应用到 Overlay（从 `refresh_dir` 拆出便于确定性单测失败路径）。
    fn apply_refresh(
        &mut self,
        norm_dir: &str,
        store: &IndexStore,
        disk_items: &FxHashMap<String, (String, u32, u64, i64)>,
        failed_names: &FxHashSet<String>,
        scan_complete: bool,
    ) -> bool {
        let mut changed = false;

        // 1. 标记主索引中该目录下已从磁盘消失（或被当前配置排除）的条目。
        //    目录条目必须用 `record_removed_dir`，否则子孙会继续可搜（P1-03）。
        //    若 readdir 迭代不完整（scan_complete=false），整轮跳过删除推断，避免误删（P2-3）。
        if scan_complete {
            if let Some(dir_id) = store.dir_id_of(norm_dir) {
                for &doc_id in store.docs_in_dir(dir_id) {
                    let idx = doc_id as usize;
                    let full = store.full_path(idx);
                    let (_, name) = split_parent_name(&full);
                    if failed_names.contains(name) {
                        // 该名字本次 metadata 失败：保留旧条目，绝不视为删除（P2-3）。
                        continue;
                    }
                    let store_kind = store.kind(idx);
                    if let Some((_disk_name, disk_kind, _size, _mtime)) = disk_items.get(&full) {
                        if store_kind == KIND_FOLDER && *disk_kind != KIND_FOLDER {
                            // P2-4：目录被同名普通文件替换 → 隐藏旧目录整棵子树（step 3 再写入新文件）。
                            self.record_removed_dir(&full);
                            changed = true;
                        }
                        continue;
                    }
                    if store_kind == KIND_FOLDER {
                        if self.tombstone_folder(&full) {
                            changed = true;
                        }
                    } else if !self.is_removed(&full) {
                        self.record_removed(&full);
                        changed = true;
                    }
                }
            }

            // 2. 标记此前在 Overlay.added 中但现在已从磁盘消失的直接子项。
            //    目录同样按子树处理；`record_removed_dir` 会顺带清理其后代 added。
            let stale_added: Vec<(String, u32)> = self
                .added
                .iter()
                .filter(|(p, _)| {
                    if !is_descendant_path(p, norm_dir) {
                        return false;
                    }
                    let rest = &p[norm_dir.len() + 1..];
                    if rest.contains(['/', '\\']) || failed_names.contains(rest) {
                        return false;
                    }
                    !disk_items.contains_key(*p)
                })
                .map(|(p, e)| (p.clone(), e.kind))
                .collect();
            for (p, kind) in stale_added {
                if kind == KIND_FOLDER {
                    self.record_removed_dir(&p);
                } else {
                    self.record_removed(&p);
                }
                changed = true;
            }
        }

        // 3. 记录新增或变更的磁盘条目。
        for (full, (_name, kind, size, mtime)) in disk_items {
            let in_store = store.find_by_path(full).and_then(|idx| {
                let (s, m) = store.metas.load(idx);
                Some((store.kind(idx), s, m))
            });
            let matches_store = match in_store {
                Some((sk, ss, sm)) if !self.is_removed(full) => {
                    if sk != *kind {
                        false
                    } else if *kind == KIND_FOLDER {
                        // 文件夹条目从不参与 stat 校准：store 的 0 是草稿值（P3：首刷不应 changed）。
                        sm == 0 || sm == *mtime
                    } else {
                        ss == *size && sm == *mtime
                    }
                }
                _ => false,
            };
            if matches_store {
                // 主索引已与磁盘一致：清掉陈旧 overlay.added 覆盖项，避免永久覆盖主索引（P3）。
                // 若路径仍受目录 tombstone 保护（重建目录场景），保留 added 以继续放行。
                if !self.removed_exact_or_ancestor(full) && self.added.remove(full).is_some() {
                    self.seq = self.seq.wrapping_add(1);
                    changed = true;
                }
                continue;
            }
            // P2-4：Overlay.added 里旧的目录条目被同名普通文件替换 → 先隐藏旧 added 子孙。
            if *kind != KIND_FOLDER && self.added.get(full).is_some_and(|e| e.kind == KIND_FOLDER)
            {
                self.record_removed_dir(full);
                changed = true;
            }
            let already_same_in_overlay = self
                .added
                .get(full)
                .is_some_and(|e| e.kind == *kind && e.size == *size && e.mtime == *mtime);
            if !already_same_in_overlay {
                // 新建/重建的同名目录是精确 added：放行目录自身并只覆盖新子项，
                // 旧子孙仍由残留的 removed_dirs 前缀屏蔽（P1-04）。
                self.record_added(full.clone(), *kind, *size, *mtime);
                changed = true;
            }
        }

        changed
    }

    /// 把目录路径标记为删除（若尚未被完整墓碑覆盖），保留原有 added 清理逻辑。
    fn tombstone_folder(&mut self, full: &str) -> bool {
        let had_added = self
            .added
            .keys()
            .any(|k| k == full || is_descendant_path(k, full));
        if !self.is_removed(full) || had_added {
            self.record_removed_dir(full);
            true
        } else {
            false
        }
    }
}

/// Treemap 构建阶段使用的 Overlay 只读快照（与实时 Overlay 解耦，缓存内自洽）。
#[derive(Clone, Debug, Default)]
pub struct OverlaySnapshot {
    pub added: Vec<OverlayEntry>,
    added_paths: FxHashSet<String>,
    exact_removed: FxHashSet<String>,
    /// 规范化目录路径（无尾部 `/`）集合。
    removed_dirs: FxHashSet<String>,
}

impl OverlaySnapshot {
    pub fn is_empty(&self) -> bool {
        self.added.is_empty() && self.exact_removed.is_empty() && self.removed_dirs.is_empty()
    }

    /// 与 `Overlay::is_removed` 同语义：精确 added 路径覆盖 tombstone。
    pub fn is_removed(&self, path: &str) -> bool {
        if self.added_paths.contains(path) {
            return false;
        }
        self.is_hidden_tombstone(path)
    }

    /// 主索引条目是否应被 Overlay 覆盖（added 覆盖旧值，或 removed）。
    pub fn is_store_overridden(&self, path: &str) -> bool {
        self.added_paths.contains(path) || self.is_hidden_tombstone(path)
    }

    #[inline]
    fn is_hidden_tombstone(&self, path: &str) -> bool {
        if self.exact_removed.contains(path) || self.removed_dirs.contains(path) {
            return true;
        }
        if self.removed_dirs.is_empty() {
            return false;
        }
        has_removed_ancestor(path, |d| self.removed_dirs.contains(d))
    }

    pub fn added_entries(&self) -> &[OverlayEntry] {
        &self.added
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::file_kind::{KIND_DOCUMENT, KIND_FOLDER};
    use crate::model::IndexBuilder;
    use std::path::{Path, PathBuf};
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn scratch(tag: &str) -> PathBuf {
        static SEQ: AtomicUsize = AtomicUsize::new(0);
        let root = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("target/test-tmp")
            .join(format!(
                "overlay_{tag}_{}_{}",
                std::process::id(),
                SEQ.fetch_add(1, Ordering::Relaxed)
            ));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        root
    }

    fn policy_for(root: &Path) -> RefreshPolicy {
        RefreshPolicy::new(&[root.to_string_lossy().into_owned()], &[], &[])
    }

    fn store_from_paths(paths: &[(&Path, u32, u64, i64)]) -> IndexStore {
        let mut b = IndexBuilder::with_capacity(paths.len());
        for (p, kind, size, mtime) in paths {
            b.push_path(&p.to_string_lossy(), *kind, *size, *mtime);
        }
        b.finish()
    }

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
        let tmp = scratch("dir");
        let f_old = tmp.join("old.txt");
        let f_new = tmp.join("new.txt");
        fs::write(&f_old, b"hello").unwrap();

        let store = store_from_paths(&[(&f_old, KIND_DOCUMENT, 5, 100)]);

        // 磁盘上删除 old.txt，新增 new.txt
        fs::remove_file(&f_old).unwrap();
        fs::write(&f_new, b"world!").unwrap();

        let dir_str = tmp.to_string_lossy().into_owned();
        let mut ov = Overlay::new();
        assert!(ov.refresh_dir(&dir_str, &store, &policy_for(&tmp)));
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

        // 从回收站还原或重建同名子文件时，精确 added 路径必须可见（旧子孙仍隐藏）
        ov.record_added("/a/sub/restored.pdf".to_string(), KIND_DOCUMENT, 20, 200);
        assert!(!ov.is_removed("/a/sub/restored.pdf"));
        assert!(ov.is_removed("/a/sub/deep/file.pdf"));

        let seq = ov.seq();
        ov.prune_before(seq);
        assert!(ov.is_empty());
        assert!(!ov.is_removed("/a/sub/deep/file.pdf"));
    }

    /// P1-04：删除目录后重建同名目录，旧子孙绝不能复活；新增子项可见。
    #[test]
    fn record_added_recreating_dir_keeps_old_descendants_hidden() {
        let mut ov = Overlay::new();
        ov.record_removed_dir("/a/sub");
        ov.record_added("/a/sub".to_string(), KIND_FOLDER, 0, 100);
        assert!(!ov.is_removed("/a/sub"), "recreated dir itself visible");
        assert!(
            ov.is_removed("/a/sub/old.pdf"),
            "old unadded descendant must stay hidden"
        );
        assert!(ov.is_removed("/a/sub/deep/old.pdf"));

        ov.record_added("/a/sub/fresh.pdf".to_string(), KIND_DOCUMENT, 7, 100);
        assert!(!ov.is_removed("/a/sub/fresh.pdf"));
        // added 路径对主索引而言属于“被覆盖”（用 Overlay 新值取代主索引旧值）。
        assert!(ov.is_overridden("/a/sub/fresh.pdf"));
        assert!(ov.is_removed("/a/sub/old.pdf"));
        assert!(!ov.is_removed("/a/sub2/old.pdf"));
    }

    /// P1-03：刷新时删除/改名一个目录，Overlay 必须屏蔽其全部子孙（库内条目与 added 条目）。
    #[test]
    fn refresh_dir_removed_folder_hides_store_and_overlay_descendants() {
        let tmp = scratch("removed_folder");
        let sub = tmp.join("sub");
        let deep = sub.join("deep");
        fs::create_dir_all(&deep).unwrap();
        let a = sub.join("a.pdf");
        let b = deep.join("b.pdf");
        let keep = tmp.join("keep.txt");
        fs::write(&a, b"a").unwrap();
        fs::write(&b, b"b").unwrap();
        fs::write(&keep, b"k").unwrap();

        let store = store_from_paths(&[
            (&keep, KIND_DOCUMENT, 1, 100),
            (&sub, KIND_FOLDER, 0, 100),
            (&a, KIND_DOCUMENT, 1, 100),
            (&deep, KIND_FOLDER, 0, 100),
            (&b, KIND_DOCUMENT, 1, 100),
        ]);
        let mut ov = Overlay::new();
        let added = sub.join("added.txt");
        ov.record_added(added.to_string_lossy().into_owned(), KIND_DOCUMENT, 3, 100);

        fs::remove_dir_all(&sub).unwrap();

        let root_str = tmp.to_string_lossy().into_owned();
        assert!(ov.refresh_dir(&root_str, &store, &policy_for(&tmp)));
        assert!(ov.is_removed(&sub.to_string_lossy()));
        assert!(ov.is_removed(&a.to_string_lossy()));
        assert!(ov.is_removed(&b.to_string_lossy()));
        assert!(ov.is_removed(&added.to_string_lossy()));
        assert!(!ov.is_removed(&keep.to_string_lossy()));

        let _ = fs::remove_dir_all(&tmp);
    }

    /// P1-03：新增目录后在 Overlay 中残留的 folder+descendants，刷新发现消失时必须整棵清掉。
    #[test]
    fn refresh_dir_stale_added_folder_removes_descendants() {
        let tmp = scratch("stale_added");
        let sub = tmp.join("sub");
        fs::create_dir_all(&sub).unwrap();
        fs::write(sub.join("x.pdf"), b"x").unwrap();
        let keep = tmp.join("keep.txt");
        fs::write(&keep, b"k").unwrap();
        let store = store_from_paths(&[(&keep, KIND_DOCUMENT, 1, 100)]);

        let root_str = tmp.to_string_lossy().into_owned();
        let mut ov = Overlay::new();
        assert!(ov.refresh_dir(&root_str, &store, &policy_for(&tmp)));
        let sub_str = sub.to_string_lossy().into_owned();
        let x_str = sub.join("x.pdf").to_string_lossy().into_owned();
        assert!(ov.added_entries().any(|e| e.path == sub_str && e.kind == KIND_FOLDER));
        ov.record_added(x_str.clone(), KIND_DOCUMENT, 1, 100);

        fs::remove_dir_all(&sub).unwrap();
        assert!(ov.refresh_dir(&root_str, &store, &policy_for(&tmp)));
        assert!(ov.is_removed(&sub_str));
        assert!(ov.is_removed(&x_str));
        assert!(!ov.added_entries().any(|e| e.path == x_str || e.path == sub_str));

        let _ = fs::remove_dir_all(&tmp);
    }

    /// P1-02：refreshDir 必须执行当前 EngineConfig 的 roots / hidden / excludeNames / excludePaths。
    #[test]
    fn refresh_dir_applies_roots_hidden_and_exclude_policy() {
        let tmp = scratch("policy");
        let outside = scratch("policy_outside");
        fs::write(tmp.join("keep.txt"), b"k").unwrap();
        fs::write(tmp.join(".env"), b"secret").unwrap();
        fs::create_dir_all(tmp.join(".git")).unwrap();
        fs::write(tmp.join(".git/config"), b"g").unwrap();
        fs::create_dir_all(tmp.join("node_modules/pkg")).unwrap();
        fs::write(tmp.join("node_modules/pkg/index.js"), b"n").unwrap();
        fs::create_dir_all(tmp.join("secret")).unwrap();
        fs::write(tmp.join("secret/a.txt"), b"s").unwrap();
        fs::create_dir_all(tmp.join("blocked_name")).unwrap();
        fs::write(tmp.join("blocked_name/b.txt"), b"b").unwrap();
        fs::write(outside.join("out.txt"), b"o").unwrap();

        let store = store_from_paths(&[
            (&tmp.join("keep.txt"), KIND_DOCUMENT, 1, 100),
            (&tmp.join(".env"), KIND_DOCUMENT, 6, 100),
            (&tmp.join("node_modules"), KIND_FOLDER, 0, 100),
            (&tmp.join("node_modules/pkg/index.js"), KIND_DOCUMENT, 1, 100),
            (&tmp.join("blocked_name"), KIND_FOLDER, 0, 100),
            (&tmp.join("blocked_name/b.txt"), KIND_DOCUMENT, 1, 100),
        ]);
        let policy = RefreshPolicy::new(
            &[tmp.to_string_lossy().into_owned()],
            &["node_modules".to_string(), "blocked_name".to_string()],
            &[tmp.join("secret").to_string_lossy().into_owned()],
        );
        let mut ov = Overlay::new();
        let root_str = tmp.to_string_lossy().into_owned();
        assert!(ov.refresh_dir(&root_str, &store, &policy));

        // 允许项保留
        assert!(!ov.is_removed(&tmp.join("keep.txt").to_string_lossy()));
        // 排除/隐藏项（即使主索引里有旧条目）必须被隐藏
        assert!(ov.is_removed(&tmp.join(".env").to_string_lossy()));
        assert!(ov.is_removed(&tmp.join("node_modules").to_string_lossy()));
        assert!(ov.is_removed(&tmp.join("node_modules/pkg/index.js").to_string_lossy()));
        assert!(ov.is_removed(&tmp.join("blocked_name").to_string_lossy()));
        assert!(ov.is_removed(&tmp.join("blocked_name/b.txt").to_string_lossy()));
        // 绝不能把被排除/隐藏项写进 Overlay.added
        let keep_str = tmp.join("keep.txt").to_string_lossy().into_owned();
        let added: Vec<&str> = ov.added_entries().map(|e| e.path.as_str()).collect();
        assert!(
            added.iter().all(|p| *p == keep_str.as_str()),
            "unexpected overlay additions: {added:?}"
        );
        assert!(ov.added_entries().all(|e| e.name != ".env" && e.name != "node_modules" && e.name != "blocked_name"));

        // 任意 outside-root / 祖先目录 refreshDir 必须被拒绝
        let before = ov.seq();
        assert!(!ov.refresh_dir(&outside.to_string_lossy(), &store, &policy));
        assert!(!ov.refresh_dir(
            &tmp.parent().unwrap().to_string_lossy(),
            &store,
            &policy
        ));
        assert_eq!(ov.seq(), before);

        let _ = fs::remove_dir_all(&tmp);
        let _ = fs::remove_dir_all(&outside);
    }

    /// P1-02：`read_dir` 返回 NotFound 时隐藏整个子树；其它读错误保持“不视为删除”的语义。
    #[test]
    fn refresh_dir_not_found_hides_subtree_and_other_errors_are_not_deleted() {
        let tmp = scratch("read_error");
        let sub = tmp.join("sub");
        fs::create_dir_all(&sub).unwrap();
        let file = tmp.join("plain.txt");
        fs::write(&file, b"x").unwrap();
        let child = sub.join("child.pdf");
        fs::write(&child, b"c").unwrap();

        let store = store_from_paths(&[
            (&file, KIND_DOCUMENT, 1, 100),
            (&sub, KIND_FOLDER, 0, 100),
            (&child, KIND_DOCUMENT, 1, 100),
        ]);
        let policy = policy_for(&tmp);
        let mut ov = Overlay::new();

        // read_dir 对普通文件返回 NotADirectory（非 NotFound）：不得标记删除。
        assert!(!ov.refresh_dir(&file.to_string_lossy(), &store, &policy));
        assert!(!ov.is_removed(&file.to_string_lossy()));

        // 目录整体消失：NotFound 必须隐藏子树并返回 changed。
        fs::remove_dir_all(&sub).unwrap();
        let sub_str = sub.to_string_lossy().into_owned();
        assert!(ov.refresh_dir(&sub_str, &store, &policy));
        assert!(ov.is_removed(&sub_str));
        assert!(ov.is_removed(&child.to_string_lossy()));

        // 重复刷新同一已隐藏目录不再报告变化。
        assert!(!ov.refresh_dir(&sub_str, &store, &policy));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[test]
    fn refresh_dir_skips_non_utf8_names_without_lossy_placeholder() {
        use std::ffi::OsString;
        use std::os::unix::ffi::OsStringExt;

        let tmp = scratch("non_utf8");
        let good = tmp.join("ok.txt");
        fs::write(&good, b"ok").unwrap();
        let bad = tmp.join(OsString::from_vec(vec![b'b', 0xff, 0xfe, b'.', b't', b'x', b't']));
        fs::write(&bad, b"bad").unwrap();
        let store = store_from_paths(&[(&good, KIND_DOCUMENT, 2, 100)]);
        let mut ov = Overlay::new();
        let root_str = tmp.to_string_lossy().into_owned();
        // 目录名本身是 UTF-8；仅子项名非 UTF-8。
        let _ = ov.refresh_dir(&root_str, &store, &policy_for(&tmp));
        let added: Vec<&str> = ov.added_entries().map(|e| e.path.as_str()).collect();
        assert!(
            added.iter().all(|p| !p.contains('\u{FFFD}')),
            "lossy placeholder path leaked into overlay: {added:?}"
        );
        assert_eq!(added.len(), 1, "non-UTF-8 entry must be skipped: {added:?}");
        assert!(added[0].ends_with("ok.txt"));
        let _ = fs::remove_dir_all(&tmp);
    }

    /// P2-40：零分配 `is_overridden_entry` 必须与 `&str` 路径版语义完全一致（含 removed_dirs 前缀）。
    #[test]
    fn is_overridden_entry_matches_path_api() {
        let mut b = IndexBuilder::with_capacity(8);
        b.push_path("/a/keep.txt", KIND_DOCUMENT, 1, 100);
        b.push_path("/a/removed.txt", KIND_DOCUMENT, 1, 100);
        b.push_path("/a/sub", KIND_FOLDER, 0, 100);
        b.push_path("/a/sub/x.pdf", KIND_DOCUMENT, 1, 100);
        b.push_path("/a/sub/deep/y.pdf", KIND_DOCUMENT, 1, 100);
        b.push_path("/a/sub/old.pdf", KIND_DOCUMENT, 1, 100);
        b.push_path("/a/new.txt", KIND_DOCUMENT, 1, 100);
        b.push_path("/a/su", KIND_FOLDER, 0, 100);
        b.push_path("/a/su/not_removed.txt", KIND_DOCUMENT, 1, 100);
        let store = b.finish();

        let mut ov = Overlay::new();
        ov.record_removed("/a/removed.txt");
        ov.record_removed_dir("/a/sub");
        ov.record_added("/a/sub/rebuilt.pdf".to_string(), KIND_DOCUMENT, 2, 100);
        ov.record_added("/a/new.txt".to_string(), KIND_DOCUMENT, 2, 100);

        for idx in 0..store.len() {
            let full = store.full_path(idx);
            assert_eq!(
                ov.is_overridden_entry(&store, idx),
                ov.is_overridden(&full),
                "mismatch for {full}"
            );
        }
        assert!(!ov.is_overridden_entry(&store, store.find_by_path("/a/keep.txt").unwrap()));
        assert!(ov.is_overridden_entry(&store, store.find_by_path("/a/removed.txt").unwrap()));
        // 旧子孙被 removed_dirs 前缀隐藏；重建目录里的新增子项是精确 added，不再隐藏。
        assert!(ov.is_overridden_entry(&store, store.find_by_path("/a/sub/old.pdf").unwrap()));
        assert!(!ov.is_removed("/a/sub/rebuilt.pdf"));
        assert!(ov.is_overridden_entry(&store, store.find_by_path("/a/sub/x.pdf").unwrap()));
        assert!(ov.is_overridden_entry(&store, store.find_by_path("/a/sub/deep/y.pdf").unwrap()));
        assert!(!ov.is_overridden_entry(&store, store.find_by_path("/a/su/not_removed.txt").unwrap()));
        assert!(ov.is_overridden_entry(&store, store.find_by_path("/a/new.txt").unwrap()));
    }

    /// 超过栈缓冲阈值（512 字节）的长路径回退分支也必须正确。
    #[test]
    fn is_overridden_entry_handles_long_paths() {
        let mut long_dir = String::from("/a");
        while long_dir.len() < 600 {
            long_dir.push_str("/segment_0123456789");
        }
        let long_file = format!("{long_dir}/file.txt");
        let keep_file = format!("{long_dir}/keep.txt");
        let mut b = IndexBuilder::with_capacity(2);
        b.push_path(&long_file, KIND_DOCUMENT, 1, 100);
        b.push_path(&keep_file, KIND_DOCUMENT, 1, 100);
        let store = b.finish();

        let mut ov = Overlay::new();
        ov.record_removed_dir(&long_dir);
        ov.record_added(long_file.clone(), KIND_DOCUMENT, 9, 100);
        // 精确 added 覆盖主索引旧值（走 >512 字节的堆拼接分支）；keep_file 在删除目录前缀下。
        assert!(ov.is_overridden_entry(&store, store.find_by_path(&long_file).unwrap()));
        assert!(ov.is_overridden_entry(&store, store.find_by_path(&keep_file).unwrap()));
    }

    /// P2-3：单条目 metadata 失败 / readdir 迭代不完整时绝不把主索引旧条目误判为删除。
    #[test]
    fn refresh_failed_entries_and_incomplete_readdir_never_tombstone() {
        let mut b = IndexBuilder::with_capacity(4);
        b.push_path("/root/keep.txt", KIND_DOCUMENT, 1, 100);
        b.push_path("/root/other.txt", KIND_DOCUMENT, 1, 100);
        b.push_path("/root/sub", KIND_FOLDER, 0, 100);
        b.push_path("/root/sub/x.pdf", KIND_DOCUMENT, 1, 100);
        let store = b.finish();
        let disk: FxHashMap<String, (String, u32, u64, i64)> = FxHashMap::default();

        let mut failed: FxHashSet<String> = FxHashSet::default();
        failed.insert("keep.txt".to_string());
        failed.insert("sub".to_string());
        let mut ov = Overlay::new();
        // other.txt 已确认消失 → 有变化；失败名字对应的条目必须保留。
        assert!(ov.apply_refresh("/root", &store, &disk, &failed, true));
        assert!(!ov.is_removed("/root/keep.txt"), "EIO/EACCES entry must not be tombstoned");
        assert!(!ov.is_removed("/root/sub"), "failed folder metadata must not tombstone folder");
        assert!(!ov.is_removed("/root/sub/x.pdf"));
        assert!(ov.is_removed("/root/other.txt"), "confirmed-absent entry still tombstoned");

        // readdir 迭代出错：整轮不做删除推断。
        let no_failed: FxHashSet<String> = FxHashSet::default();
        let mut ov_incomplete = Overlay::new();
        assert!(!ov_incomplete.apply_refresh("/root", &store, &disk, &no_failed, false));
        for p in ["/root/keep.txt", "/root/other.txt", "/root/sub", "/root/sub/x.pdf"] {
            assert!(!ov_incomplete.is_removed(p), "incomplete readdir must not tombstone {p}");
        }

        // 失败名字同样保护已存在的 overlay.added，不能误清成 removed。
        let mut ov_added = Overlay::new();
        ov_added.record_added("/root/keep.txt".to_string(), KIND_DOCUMENT, 1, 100);
        let mut failed_only_keep: FxHashSet<String> = FxHashSet::default();
        failed_only_keep.insert("keep.txt".to_string());
        let _ = ov_added.apply_refresh("/root", &store, &disk, &failed_only_keep, true);
        assert!(ov_added.added_entries().any(|e| e.path == "/root/keep.txt"));
    }

    /// P2-4：目录被同名普通文件替换时，必须隐藏旧目录下的 store/added 子孙。
    #[test]
    fn refresh_dir_folder_replaced_by_file_hides_store_and_added_descendants() {
        let tmp = scratch("dir_to_file");
        let sub = tmp.join("sub");
        fs::create_dir_all(&sub).unwrap();
        let old = sub.join("old.pdf");
        let keep = tmp.join("keep.txt");
        fs::write(&old, b"old").unwrap();
        fs::write(&keep, b"k").unwrap();
        let old_size = fs::metadata(&old).unwrap().len();
        let store = store_from_paths(&[
            (&keep, KIND_DOCUMENT, 1, 100),
            (&sub, KIND_FOLDER, 0, 100),
            (&old, KIND_DOCUMENT, old_size, 100),
        ]);
        let mut ov = Overlay::new();
        let added_child = sub.join("added_child.pdf");
        ov.record_added(added_child.to_string_lossy().into_owned(), KIND_DOCUMENT, 3, 100);

        fs::remove_dir_all(&sub).unwrap();
        fs::write(&sub, b"now a regular file").unwrap();

        let root_str = tmp.to_string_lossy().into_owned();
        assert!(ov.refresh_dir(&root_str, &store, &policy_for(&tmp)));
        let sub_str = sub.to_string_lossy().into_owned();
        let old_str = old.to_string_lossy().into_owned();
        let added_child_str = added_child.to_string_lossy().into_owned();
        let keep_str = keep.to_string_lossy().into_owned();
        assert!(!ov.is_removed(&sub_str), "replacement regular file itself must stay visible");
        assert!(ov.is_removed(&old_str), "old store descendant must be hidden");
        assert!(ov.is_removed(&added_child_str), "old added descendant must be hidden");
        assert!(!ov.is_removed(&keep_str));
        let added: Vec<_> = ov.added_entries().collect();
        assert!(added.iter().any(|e| e.path == sub_str && e.kind != KIND_FOLDER));
        assert!(!added
            .iter()
            .any(|e| e.path == added_child_str || e.path == old_str));
        let _ = fs::remove_dir_all(&tmp);
    }

    /// P3：store 文件夹草稿 meta `(0, *)` 与磁盘目录匹配，首次 refresh 不应报 changed。
    #[test]
    fn refresh_dir_draft_folder_meta_matches_on_first_call() {
        let tmp = scratch("draft_folder");
        let sub = tmp.join("sub");
        fs::create_dir_all(&sub).unwrap();
        let f = sub.join("a.txt");
        fs::write(&f, b"abc").unwrap();
        let fm = fs::metadata(&f).unwrap();
        let fsize = fm.len();
        let fmtime = mtime_secs(&fm);
        let store = store_from_paths(&[
            (&sub, KIND_FOLDER, 0, 0),
            (&f, KIND_DOCUMENT, fsize, fmtime),
        ]);
        let mut ov = Overlay::new();
        let root_str = tmp.to_string_lossy().into_owned();
        assert!(
            !ov.refresh_dir(&root_str, &store, &policy_for(&tmp)),
            "draft folder meta (0) must match disk folder on first refresh"
        );
        assert!(ov.is_empty());
        let _ = fs::remove_dir_all(&tmp);
    }

    /// P2-4：仅存在于 Overlay.added 的目录被同名普通文件替换时，也必须隐藏旧 added 子孙。
    #[test]
    fn refresh_dir_added_folder_replaced_by_file_hides_added_descendants() {
        let tmp = scratch("added_folder_to_file");
        let sub = tmp.join("sub");
        fs::create_dir_all(&sub).unwrap();
        let child = sub.join("added.pdf");
        fs::write(&child, b"x").unwrap();
        let keep = tmp.join("keep.txt");
        fs::write(&keep, b"k").unwrap();
        let km = fs::metadata(&keep).unwrap();
        let store = store_from_paths(&[(&keep, KIND_DOCUMENT, km.len(), mtime_secs(&km))]);

        let root_str = tmp.to_string_lossy().into_owned();
        let sub_str = sub.to_string_lossy().into_owned();
        let child_str = child.to_string_lossy().into_owned();
        let mut ov = Overlay::new();
        assert!(ov.refresh_dir(&root_str, &store, &policy_for(&tmp)));
        assert!(ov.refresh_dir(&sub_str, &store, &policy_for(&tmp)));
        assert!(ov.added_entries().any(|e| e.path == sub_str && e.kind == KIND_FOLDER));
        assert!(ov.added_entries().any(|e| e.path == child_str));

        fs::remove_dir_all(&sub).unwrap();
        fs::write(&sub, b"now a regular file").unwrap();
        assert!(ov.refresh_dir(&root_str, &store, &policy_for(&tmp)));
        assert!(!ov.is_removed(&sub_str));
        assert!(ov.is_removed(&child_str), "old added descendant must be hidden");
        let added: Vec<_> = ov.added_entries().collect();
        assert!(added.iter().any(|e| e.path == sub_str && e.kind != KIND_FOLDER));
        assert!(!added.iter().any(|e| e.path == child_str));
        let _ = fs::remove_dir_all(&tmp);
    }

    /// P3：store 已与磁盘一致时，陈旧 overlay.added 必须清除（不能永久覆盖主索引）。
    #[test]
    fn refresh_clears_stale_overlay_added_when_disk_matches_store() {
        let tmp = scratch("stale_added_clear");
        let f = tmp.join("same.txt");
        fs::write(&f, b"abc").unwrap();
        let fm = fs::metadata(&f).unwrap();
        let store = store_from_paths(&[(&f, KIND_DOCUMENT, fm.len(), mtime_secs(&fm))]);
        let mut ov = Overlay::new();
        ov.record_added(f.to_string_lossy().into_owned(), KIND_DOCUMENT, 999, 1);
        let root_str = tmp.to_string_lossy().into_owned();
        assert!(ov.refresh_dir(&root_str, &store, &policy_for(&tmp)));
        assert!(
            ov.added_entries().next().is_none(),
            "stale overlay.added must be cleared when store matches disk"
        );
        assert!(!ov.is_removed(&f.to_string_lossy()));
        let _ = fs::remove_dir_all(&tmp);
    }
}
