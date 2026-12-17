//! Squarified Treemap 聚合与布局（闪搜「空间分布」视图的 Rust 核心）。
//!
//! # 版权归属
//!
//! 本文件中的 Squarified 布局算法（`squarify` / `worst_ratio` / 行条带切分与
//! 标题带策略）移植、改写自 [disktree](https://github.com/tobi/disktree) 的
//! `crates/disktree-core/src/treemap.rs`，遵循 MIT License：
//!
//! MIT License
//!
//! Copyright (c) 2026 Tobi Lütke
//!
//! Permission is hereby granted, free of charge, to any person obtaining a copy
//! of this software and associated documentation files (the "Software"), to deal
//! in the Software without restriction, including without limitation the rights
//! to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//! copies of the Software, and to permit persons to whom the Software is
//! furnished to do so, subject to the following conditions:
//!
//! The above copyright notice and this permission notice shall be included in all
//! copies or substantial portions of the Software.
//!
//! THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//! IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//! FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//! AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//! LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//! OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//! SOFTWARE.
//!
//! 目录聚合、缓存键与前端汇总契约是闪搜自有实现。
//!
//! # 分层约束
//!
//! 本模块是纯数据层：只依赖 `IndexStore`，不接触 N-API、不接触文件系统、
//! **不输出任何路径或文件名日志**。跨语言 DTO 转换在 `napi_api.rs` 完成。

use crate::file_kind::{
    KIND_ARCHIVE, KIND_AUDIO, KIND_CODE, KIND_DOCUMENT, KIND_FOLDER, KIND_IMAGE, KIND_OTHER,
    KIND_VIDEO,
};
use crate::index::IndexSnapshot;
use crate::model::{split_parent_name, IndexStore};
use crate::overlay::{Overlay, OverlaySnapshot};
use rustc_hash::FxHashMap;
use std::hash::Hasher;
use std::sync::Arc;

/// 元数据校准期间的重建步长：每完成这么多条目重建一次聚合树。
/// 窗口 Resize / 下钻 / 切换 metric / max_depth 都命中缓存，不触发重建。
pub const META_DONE_STEP: usize = 256;

/// 布局常量，与 SPEC-TREEMAP-VIEW.md 3.1 一致。
const PADDING_OUTER: f32 = 4.5;
const PADDING: f32 = 2.0;
const MIN_TILE: f32 = 6.0;
const MAX_CHILDREN: usize = 96;
const HEADER: f32 = 26.0;
const HEADER_INNER: f32 = 20.0;

/// 六种语义类型 + Other，槽位固定，直接对应 `TreemapKindStat[]` 的下标。
const KIND_ORDER: [u32; 7] = [
    KIND_DOCUMENT,
    KIND_IMAGE,
    KIND_VIDEO,
    KIND_AUDIO,
    KIND_CODE,
    KIND_ARCHIVE,
    KIND_OTHER,
];
const KIND_SLOTS: usize = KIND_ORDER.len();

#[inline]
fn kind_slot(kind: u32) -> usize {
    match kind {
        KIND_DOCUMENT => 0,
        KIND_IMAGE => 1,
        KIND_VIDEO => 2,
        KIND_AUDIO => 3,
        KIND_CODE => 4,
        KIND_ARCHIVE => 5,
        _ => 6,
    }
}

/// 布局度量：0 = 字节数，1 = 文件数。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Metric {
    Bytes,
    Files,
}

impl Metric {
    pub fn from_u32(value: u32) -> Self {
        if value == 1 { Self::Files } else { Self::Bytes }
    }
}

/// 视口像素矩形（未缩放布局坐标系）。
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Rect {
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
}

impl Rect {
    fn new(x: f32, y: f32, w: f32, h: f32) -> Self {
        Self { x, y, w, h }
    }

    fn right(&self) -> f32 {
        self.x + self.w
    }

    fn bottom(&self) -> f32 {
        self.y + self.h
    }

    #[cfg(test)]
    fn area(&self) -> f32 {
        self.w.max(0.0) * self.h.max(0.0)
    }

    fn inset(&self, padding: f32) -> Self {
        let w = (self.w - 2.0 * padding).max(0.0);
        let h = (self.h - 2.0 * padding).max(0.0);
        Self::new(self.x + padding, self.y + padding, w, h)
    }
}

/// 可见瓦片。字段与 `TreemapTile` DTO 一一对应（跨语言层只做类型转换）。
#[derive(Clone, Debug)]
pub struct Tile {
    pub id: String,
    pub name: String,
    pub path: String,
    pub parent_path: String,
    pub is_dir: bool,
    pub is_others: bool,
    pub others_count: u32,
    pub kind: u32,
    pub bytes: u64,
    pub files: u64,
    pub depth: u32,
    pub subdivided: bool,
    pub rect: Rect,
    pub header: Option<Rect>,
}

#[derive(Clone, Debug)]
pub struct KindStat {
    pub kind: u32,
    pub bytes: u64,
    pub files: u64,
}

#[derive(Clone, Debug)]
pub struct TopItem {
    pub name: String,
    pub path: String,
    pub is_dir: bool,
    pub kind: u32,
    pub bytes: u64,
    pub files: u64,
}

#[derive(Clone, Debug, Default)]
pub struct TreemapResult {
    pub root_path: String,
    pub root_name: String,
    pub total_bytes: u64,
    pub total_files: u64,
    pub calibrating: bool,
    pub tiles: Vec<Tile>,
    pub kind_stats: Vec<KindStat>,
    pub top_children: Vec<TopItem>,
}

/// 路径的显示名。虚拟根固定叫「全部目录」。
pub fn root_name_of(path: &str) -> String {
    if path.is_empty() {
        return "全部目录".to_string();
    }
    let (_, name) = split_parent_name(path);
    if name.is_empty() {
        path.to_string()
    } else {
        name.to_string()
    }
}

/// 与 `scanner::dedup_roots` 同构的根目录规范化（去掉尾部分隔符）。
fn normalize_root(root: &str) -> String {
    let trimmed = root.trim_end_matches(['/', '\\']);
    if trimmed.is_empty() && root.starts_with('/') {
        "/".to_string()
    } else {
        trimmed.to_string()
    }
}

fn is_same_or_under(path: &str, root: &str) -> bool {
    if path == root {
        return true;
    }
    if root == "/" {
        return path.starts_with('/');
    }
    match path.strip_prefix(root) {
        Some(rest) => rest.starts_with('/') || rest.starts_with('\\'),
        None => false,
    }
}

fn hash_roots(roots: &[String]) -> u64 {
    let mut hasher = rustc_hash::FxHasher::default();
    for root in roots {
        hasher.write_usize(root.len());
        hasher.write(root.as_bytes());
    }
    hasher.finish()
}

/// 聚合树缓存键：索引指针/代次 + 校准进度桶 + 根目录集合。
///
/// `store_ptr` 与 `generation` 同时存在，防止旧 store 被释放后地址复用造成误命中。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CacheKey {
    store_ptr: u64,
    generation: u64,
    roots_hash: u64,
    meta_bucket: u32,
    calibration_done: bool,
    /// Overlay 变更序号：refresh/remove/hydrate/清空后即使 store 未换代也必须重建聚合树。
    overlay_seq: u64,
}

impl CacheKey {
    /// 仅供测试构造，避免把内部字段暴露成公共 API。
    #[cfg(test)]
    fn synthetic(generation: u64, roots: &[String], meta_done: usize, calibration_done: bool) -> Self {
        Self {
            store_ptr: 0,
            generation,
            roots_hash: hash_roots(roots),
            meta_bucket: (meta_done / META_DONE_STEP) as u32,
            calibration_done,
            overlay_seq: 0,
        }
    }
}

pub fn make_cache_key(
    store: &Arc<IndexStore>,
    generation: u64,
    snapshot: &IndexSnapshot,
    roots: &[String],
    overlay_seq: u64,
) -> CacheKey {
    CacheKey {
        store_ptr: Arc::as_ptr(store) as u64,
        generation,
        roots_hash: hash_roots(roots),
        meta_bucket: (snapshot.meta_done / META_DONE_STEP) as u32,
        calibration_done: !snapshot.calibrating,
        overlay_seq,
    }
}

/// 聚合树目录节点（仅存储目录，绝不为文件建树节点；文件在可见布局时直接零拷贝读取 `IndexStore`）。
/// 目录的 `bytes/files/kind_*` 是所有子孙文件的合计，绝不包含目录条目自身的 st_size。
struct DirNode {
    /// 仅当该目录不在 `IndexStore::dir_arena` 中（例如纯合成中间祖先）时持有路径字符串；
    /// 99.9% 的真实目录直接按 `store_dir_id` 零拷贝借用 `IndexStore::dir_path`，零堆分配。
    synth_path: Option<Box<str>>,
    parent: u32,
    /// 对应 `IndexStore::dirs` 下标；仅作为中间祖先合成且 `store` 中无直属文件时为 `u32::MAX`。
    store_dir_id: u32,
    bytes: u64,
    files: u64,
    kind_bytes: [u64; KIND_SLOTS],
    kind_files: [u64; KIND_SLOTS],
    child_dirs: Vec<u32>,
}

impl DirNode {
    fn dir(path: &str) -> Self {
        Self {
            synth_path: if path.is_empty() {
                None
            } else {
                Some(path.to_string().into_boxed_str())
            },
            parent: u32::MAX,
            store_dir_id: u32::MAX,
            bytes: 0,
            files: 0,
            kind_bytes: [0; KIND_SLOTS],
            kind_files: [0; KIND_SLOTS],
            child_dirs: Vec::new(),
        }
    }

    #[inline]
    fn path_str<'a>(&'a self, store: &'a IndexStore) -> &'a str {
        if self.store_dir_id != u32::MAX {
            store.dir_path(self.store_dir_id)
        } else {
            self.synth_path.as_deref().unwrap_or("")
        }
    }

    #[inline]
    fn name<'a>(&'a self, store: &'a IndexStore) -> &'a str {
        let p = self.path_str(store);
        if p.is_empty() {
            return "全部目录";
        }
        let (_, name) = split_parent_name(p);
        if name.is_empty() {
            p
        } else {
            name
        }
    }

    #[inline]
    fn add_totals(
        &mut self,
        bytes: u64,
        files: u64,
        kb: &[u64; KIND_SLOTS],
        kf: &[u64; KIND_SLOTS],
    ) {
        self.bytes = self.bytes.saturating_add(bytes);
        self.files = self.files.saturating_add(files);
        for i in 0..KIND_SLOTS {
            self.kind_bytes[i] = self.kind_bytes[i].saturating_add(kb[i]);
            self.kind_files[i] = self.kind_files[i].saturating_add(kf[i]);
        }
    }

    /// 主类型：先按字节取最大；全零（校准初期）退化到文件数，仍全零则用 Other。
    fn dominant_kind(&self) -> u32 {
        let mut best = 0usize;
        for i in 1..KIND_SLOTS {
            if self.kind_bytes[i] > self.kind_bytes[best] {
                best = i;
            }
        }
        if self.kind_bytes[best] == 0 {
            for i in 1..KIND_SLOTS {
                if self.kind_files[i] > self.kind_files[best] {
                    best = i;
                }
            }
        }
        if self.kind_bytes[best] == 0 && self.kind_files[best] == 0 {
            KIND_OTHER
        } else {
            KIND_ORDER[best]
        }
    }
}

/// 一次扫描代内的不可变目录聚合树（不含文件节点，百万级文件场景内存降低 >95%）。
struct AggregatedTree {
    nodes: Vec<DirNode>,
    /// 建树期临时索引；`attach_roots()` 完成后立刻清空释放全部重复 `String`，改由 `sorted_ids` 二分查找。
    by_path: FxHashMap<String, u32>,
    /// 按 `nodes[id].path` 字典序排列的目录节点下标（每目录仅 4B，替代 `FxHashMap<String, u32>`）。
    sorted_ids: Vec<u32>,
    root_indices: Vec<u32>,
}

impl AggregatedTree {
    fn new() -> Self {
        Self {
            nodes: vec![DirNode::dir("")],
            by_path: FxHashMap::default(),
            sorted_ids: Vec::new(),
            root_indices: Vec::new(),
        }
    }

    fn find_dir(&self, store: &IndexStore, path: &str) -> Option<u32> {
        self.sorted_ids
            .binary_search_by(|&id| self.nodes[id as usize].path_str(store).cmp(path))
            .ok()
            .map(|pos| self.sorted_ids[pos])
    }

    #[cfg(test)]
    fn approx_heap_bytes(&self) -> usize {
        let mut total = self.nodes.capacity() * std::mem::size_of::<DirNode>();
        for n in &self.nodes {
            if let Some(ref s) = n.synth_path {
                total += s.len();
            }
            total += n.child_dirs.capacity() * std::mem::size_of::<u32>();
        }
        total += self.by_path.capacity() * (std::mem::size_of::<(String, u32)>() + 1);
        for k in self.by_path.keys() {
            total += k.capacity();
        }
        total += self.sorted_ids.capacity() * std::mem::size_of::<u32>();
        total += self.root_indices.capacity() * std::mem::size_of::<u32>();
        total
    }

    /// 确保目录节点存在，并沿路径建立父链。返回值永不为 0（空串表示虚拟根）。
    fn ensure_dir(&mut self, path: &str) -> u32 {
        if path.is_empty() {
            return 0;
        }
        if let Some(&idx) = self.by_path.get(path) {
            return idx;
        }
        let mut chain: Vec<String> = Vec::new();
        let mut cursor = path;
        let mut anchor = u32::MAX;
        loop {
            if cursor.is_empty() {
                break;
            }
            if let Some(&idx) = self.by_path.get(cursor) {
                anchor = idx;
                break;
            }
            chain.push(cursor.to_string());
            let (parent, _) = split_parent_name(cursor);
            if parent == cursor {
                break;
            }
            cursor = parent;
        }
        // 从最远祖先向 path 方向创建：新节点的 parent 是上一层，方向不能反。
        let mut parent_idx = anchor;
        for ancestor in chain.iter().rev() {
            let idx = self.nodes.len() as u32;
            let mut node = DirNode::dir(ancestor);
            node.parent = parent_idx;
            self.nodes.push(node);
            self.by_path.insert(ancestor.clone(), idx);
            if parent_idx != u32::MAX {
                self.nodes[parent_idx as usize].child_dirs.push(idx);
            }
            parent_idx = idx;
        }
        self.by_path[path]
    }

    /// 将单个目录的直属文件合计一次性向上汇总到自身及所有祖先（不含虚拟根）。
    fn accumulate_dir_up(
        &mut self,
        dir_idx: u32,
        bytes: u64,
        files: u64,
        kb: &[u64; KIND_SLOTS],
        kf: &[u64; KIND_SLOTS],
    ) {
        let mut cursor = dir_idx;
        while cursor != u32::MAX && cursor != 0 {
            self.nodes[cursor as usize].add_totals(bytes, files, kb, kf);
            cursor = self.nodes[cursor as usize].parent;
        }
    }

    /// 把选中的扫描根挂到虚拟根下；被更浅根覆盖的子根已在调用方剔除。
    fn attach_roots(&mut self, store: &IndexStore) {
        for &idx in &self.root_indices {
            let old = self.nodes[idx as usize].parent;
            if old != u32::MAX && old != 0 {
                self.nodes[old as usize].child_dirs.retain(|c| *c != idx);
            }
            self.nodes[idx as usize].parent = 0;
            self.nodes[0].child_dirs.push(idx);
        }
        // 虚拟根的总量 = 各扫描根之和（根级节点已包含全部子孙）。
        for &idx in &self.root_indices {
            let (bytes, files, kind_bytes, kind_files) = {
                let n = &self.nodes[idx as usize];
                (n.bytes, n.files, n.kind_bytes, n.kind_files)
            };
            self.nodes[0].add_totals(bytes, files, &kind_bytes, &kind_files);
        }
        self.nodes.shrink_to_fit();
        for n in &mut self.nodes {
            n.child_dirs.shrink_to_fit();
        }
        let mut sorted: Vec<u32> = (1..self.nodes.len() as u32).collect();
        sorted.sort_unstable_by(|&a, &b| {
            self.nodes[a as usize]
                .path_str(store)
                .cmp(self.nodes[b as usize].path_str(store))
        });
        sorted.shrink_to_fit();
        self.sorted_ids = sorted;
        // 立刻释放建树期 HashMap 及其全部重复 String 键，仅保留 4B/目录的有序下标。
        self.by_path = FxHashMap::default();
    }
}

fn build_tree(
    store: &IndexStore,
    roots: &[String],
    overlay: Option<&OverlaySnapshot>,
) -> AggregatedTree {
    let mut normalized: Vec<String> = roots.iter().map(|r| normalize_root(r)).collect();
    normalized.retain(|r| !r.is_empty());
    normalized.sort_by(|a, b| a.len().cmp(&b.len()).then_with(|| a.cmp(b)));
    normalized.dedup();
    // 父子同时配置时只保留浅根，避免子根被重挂后丢掉兄弟权重。
    let mut selected: Vec<String> = Vec::new();
    for root in normalized {
        if !selected.iter().any(|p| is_same_or_under(&root, p)) {
            selected.push(root);
        }
    }

    let empty_snapshot = OverlaySnapshot::default();
    let ov = overlay.unwrap_or(&empty_snapshot);
    let has_overlay = !ov.is_empty();

    let mut tree = AggregatedTree::new();
    let existing: Vec<String> = selected
        .iter()
        .filter(|root| {
            store.dir_id_of(root).is_some()
                || (0..store.dir_count())
                    .any(|d| is_same_or_under(store.dir_path(d as u32), root))
                || ov
                    .added_entries()
                    .iter()
                    .any(|e| is_same_or_under(&e.path, root))
        })
        .cloned()
        .collect();
    for root in &existing {
        let idx = tree.ensure_dir(root);
        tree.root_indices.push(idx);
    }

    // 仅遍历目录表（通常仅为总条目数的 1/15~1/20），每个目录合并直属文件后只做一次祖先汇总。
    for dir_id in 0..store.dir_count() {
        let dir_path = store.dir_path(dir_id as u32);
        if !existing.iter().any(|root| is_same_or_under(dir_path, root)) {
            continue;
        }
        if has_overlay && ov.is_removed(dir_path) {
            continue;
        }
        let dir_node_idx = tree.ensure_dir(dir_path);
        let node = &mut tree.nodes[dir_node_idx as usize];
        node.store_dir_id = dir_id as u32;
        // 已绑定到 IndexStore::dir_arena，立即释放临时堆路径字符串。
        node.synth_path = None;

        let mut dir_bytes = 0u64;
        let mut dir_files = 0u64;
        let mut dir_kb = [0u64; KIND_SLOTS];
        let mut dir_kf = [0u64; KIND_SLOTS];

        for &doc_id in store.docs_in_dir(dir_id as u32) {
            let idx = doc_id as usize;
            let kind = u32::from(store.entries[idx].kind);
            if kind == KIND_FOLDER {
                // 目录条目只用于还原空目录层级；其 st_size 绝不累加。
                let full = store.full_path(idx);
                if has_overlay && ov.is_store_overridden(&full) {
                    continue;
                }
                tree.ensure_dir(&full);
                continue;
            }
            if has_overlay {
                let full = store.full_path(idx);
                if ov.is_store_overridden(&full) {
                    continue;
                }
            }
            let (bytes, _) = store.metas.load(idx);
            dir_bytes = dir_bytes.saturating_add(bytes);
            dir_files = dir_files.saturating_add(1);
            let slot = kind_slot(kind);
            dir_kb[slot] = dir_kb[slot].saturating_add(bytes);
            dir_kf[slot] = dir_kf[slot].saturating_add(1);
        }

        if dir_files > 0 {
            tree.accumulate_dir_up(dir_node_idx, dir_bytes, dir_files, &dir_kb, &dir_kf);
        }
    }

    // P2-07：把 Overlay 新增/覆盖条目并入聚合树。
    // 与主索引同路径的 added 条目已在上面通过 `is_store_overridden` 跳过旧值，不会重复计数。
    if has_overlay {
        for entry in ov.added_entries() {
            if !existing.iter().any(|root| is_same_or_under(&entry.path, root)) {
                continue;
            }
            if entry.kind == KIND_FOLDER {
                tree.ensure_dir(&entry.path);
                continue;
            }
            let (parent_path, _) = split_parent_name(&entry.path);
            let dir_idx = tree.ensure_dir(parent_path);
            let slot = kind_slot(entry.kind);
            let mut kb = [0u64; KIND_SLOTS];
            let mut kf = [0u64; KIND_SLOTS];
            kb[slot] = entry.size;
            kf[slot] = 1;
            tree.accumulate_dir_up(dir_idx, entry.size, 1, &kb, &kf);
        }
    }
    tree.attach_roots(store);
    tree
}

/// 聚合树缓存：仅在扫描代次 / 校准进度 / 根目录集合变化时重建。
pub struct TreemapCache {
    key: CacheKey,
    store: Arc<IndexStore>,
    tree: AggregatedTree,
    /// 来自同一次快照的真实校准状态；布局只透传，不根据字节数伪造。
    calibrating: bool,
    /// 构建缓存时的 Overlay 只读快照（added 条目 + tombstone）；空时零开销。
    overlay: OverlaySnapshot,
    /// 父目录路径 → `overlay.added` 下标（仅非文件夹条目），供子项合并时 O(1) 取用。
    added_by_dir: FxHashMap<String, Vec<u32>>,
}

#[derive(Clone, Copy)]
enum ChildItem {
    Dir(u32),
    File(u32),
    /// `TreemapCache::overlay.added` 中的下标（Overlay 新增/覆盖的文件）。
    Overlay(u32),
}

impl ChildItem {
    #[inline]
    fn bytes(self, tree: &AggregatedTree, store: &IndexStore, overlay: &OverlaySnapshot) -> u64 {
        match self {
            ChildItem::Dir(idx) => tree.nodes[idx as usize].bytes,
            ChildItem::File(doc_id) => store.metas.load(doc_id as usize).0,
            ChildItem::Overlay(i) => overlay.added[i as usize].size,
        }
    }

    #[inline]
    fn files(self, tree: &AggregatedTree) -> u64 {
        match self {
            ChildItem::Dir(idx) => tree.nodes[idx as usize].files,
            ChildItem::File(_) | ChildItem::Overlay(_) => 1,
        }
    }

    #[inline]
    fn value(
        self,
        tree: &AggregatedTree,
        store: &IndexStore,
        overlay: &OverlaySnapshot,
        metric: Metric,
    ) -> u64 {
        match metric {
            Metric::Bytes => self.bytes(tree, store, overlay),
            Metric::Files => self.files(tree),
        }
    }

    #[inline]
    fn is_dir(self) -> bool {
        matches!(self, ChildItem::Dir(_))
    }

    #[inline]
    fn kind(self, tree: &AggregatedTree, store: &IndexStore, overlay: &OverlaySnapshot) -> u32 {
        match self {
            ChildItem::Dir(idx) => tree.nodes[idx as usize].dominant_kind(),
            ChildItem::File(doc_id) => u32::from(store.entries[doc_id as usize].kind),
            ChildItem::Overlay(i) => overlay.added[i as usize].kind,
        }
    }

    fn path_string(
        self,
        tree: &AggregatedTree,
        store: &IndexStore,
        overlay: &OverlaySnapshot,
    ) -> String {
        match self {
            ChildItem::Dir(idx) => tree.nodes[idx as usize].path_str(store).to_string(),
            ChildItem::File(doc_id) => store.full_path(doc_id as usize),
            ChildItem::Overlay(i) => overlay.added[i as usize].path.clone(),
        }
    }

    fn name_str<'a>(
        self,
        tree: &'a AggregatedTree,
        store: &'a IndexStore,
        overlay: &'a OverlaySnapshot,
    ) -> &'a str {
        match self {
            ChildItem::Dir(idx) => tree.nodes[idx as usize].name(store),
            ChildItem::File(doc_id) => store.name(doc_id as usize),
            ChildItem::Overlay(i) => &overlay.added[i as usize].name,
        }
    }

    fn cmp_path(
        self,
        other: Self,
        tree: &AggregatedTree,
        store: &IndexStore,
        overlay: &OverlaySnapshot,
    ) -> std::cmp::Ordering {
        // 同父目录下比较完整路径：若二者同为当前目录的直属子项，比较 name 即可；
        // 跨根（如虚拟根下各扫描根）按完整路径比较，保持完全确定性。
        match (self, other) {
            (ChildItem::Dir(a), ChildItem::Dir(b)) => tree.nodes[a as usize]
                .path_str(store)
                .cmp(tree.nodes[b as usize].path_str(store)),
            (ChildItem::File(a), ChildItem::File(b)) => {
                let da = store.dir_path(store.entries[a as usize].parent_id);
                let db = store.dir_path(store.entries[b as usize].parent_id);
                da.cmp(db)
                    .then_with(|| store.name(a as usize).cmp(store.name(b as usize)))
            }
            (ChildItem::Overlay(a), ChildItem::Overlay(b)) => {
                overlay.added[a as usize].path.cmp(&overlay.added[b as usize].path)
            }
            (ChildItem::File(a), ChildItem::Overlay(b)) => {
                let ea = &store.entries[a as usize];
                let da = store.dir_path(ea.parent_id);
                let eb = &overlay.added[b as usize];
                let (db, _) = split_parent_name(&eb.path);
                da.cmp(db)
                    .then_with(|| store.name(a as usize).cmp(eb.name.as_str()))
            }
            (ChildItem::Overlay(a), ChildItem::File(b)) => {
                let ea = &overlay.added[a as usize];
                let eb = &store.entries[b as usize];
                let da = store.dir_path(eb.parent_id);
                let (pa, _) = split_parent_name(&ea.path);
                pa.cmp(da)
                    .then_with(|| ea.name.as_str().cmp(store.name(b as usize)))
            }
            _ => self
                .path_string(tree, store, overlay)
                .cmp(&other.path_string(tree, store, overlay)),
        }
    }
}

fn collect_ranked_children(
    tree: &AggregatedTree,
    store: &IndexStore,
    parent: usize,
    metric: Metric,
    overlay: &OverlaySnapshot,
    added_by_dir: &FxHashMap<String, Vec<u32>>,
) -> Vec<ChildItem> {
    let dir_node = &tree.nodes[parent];
    let mut ranked: Vec<ChildItem> = Vec::with_capacity(dir_node.child_dirs.len());
    for &c in &dir_node.child_dirs {
        let item = ChildItem::Dir(c);
        if item.value(tree, store, overlay, metric) > 0 {
            ranked.push(item);
        }
    }
    let has_overlay = !overlay.is_empty();
    if dir_node.store_dir_id != u32::MAX {
        for &doc_id in store.docs_in_dir(dir_node.store_dir_id) {
            let idx = doc_id as usize;
            if u32::from(store.entries[idx].kind) == KIND_FOLDER {
                continue;
            }
            if has_overlay {
                let full = store.full_path(idx);
                if overlay.is_store_overridden(&full) {
                    continue;
                }
            }
            let item = ChildItem::File(doc_id);
            if item.value(tree, store, overlay, metric) > 0 {
                ranked.push(item);
            }
        }
    }
    if has_overlay {
        if let Some(ids) = added_by_dir.get(dir_node.path_str(store)) {
            for &i in ids {
                let item = ChildItem::Overlay(i);
                if item.value(tree, store, overlay, metric) > 0 {
                    ranked.push(item);
                }
            }
        }
    }
    ranked.sort_by(|&a, &b| {
        b.value(tree, store, overlay, metric)
            .cmp(&a.value(tree, store, overlay, metric))
            .then_with(|| a.cmp_path(b, tree, store, overlay))
    });
    ranked
}

impl TreemapCache {
    #[cfg(test)]
    pub fn build(store: Arc<IndexStore>, roots: &[String], key: CacheKey) -> Self {
        Self::build_with_overlay(store, roots, key, None)
    }

    pub fn build_with_overlay(
        store: Arc<IndexStore>,
        roots: &[String],
        key: CacheKey,
        overlay: Option<&Overlay>,
    ) -> Self {
        let snapshot = overlay.map(|ov| ov.filter_snapshot()).unwrap_or_default();
        let tree = build_tree(&store, roots, Some(&snapshot));
        let mut added_by_dir: FxHashMap<String, Vec<u32>> = FxHashMap::default();
        for (i, entry) in snapshot.added.iter().enumerate() {
            if entry.kind == KIND_FOLDER {
                continue;
            }
            let (parent, _) = split_parent_name(&entry.path);
            added_by_dir
                .entry(parent.to_string())
                .or_default()
                .push(i as u32);
        }
        Self {
            key,
            store,
            tree,
            calibrating: !key.calibration_done,
            overlay: snapshot,
            added_by_dir,
        }
    }

    pub fn is_fresh(&self, key: CacheKey) -> bool {
        self.key == key
    }

    #[cfg(test)]
    pub fn key(&self) -> CacheKey {
        self.key
    }

    /// 生成当前 `root_path` 的可见瓦片与汇总；Resize / 下钻 / 切 metric 均走这里。
    pub fn layout(
        &self,
        root_path: &str,
        width: f32,
        height: f32,
        max_depth: u32,
        metric: Metric,
    ) -> TreemapResult {
        // 入口统一规范化：调用方传 "/a/" 与 "/a" 必须命中同一节点。
        let normalized = if root_path.is_empty() {
            String::new()
        } else {
            normalize_root(root_path)
        };
        let root_path = normalized.as_str();
        let mut result = TreemapResult {
            root_path: root_path.to_string(),
            root_name: root_name_of(root_path),
            calibrating: self.calibrating,
            ..TreemapResult::default()
        };
        let root_idx = if root_path.is_empty() {
            0usize
        } else {
            match self.tree.find_dir(&self.store, root_path) {
                Some(idx) => idx as usize,
                None => return result,
            }
        };
        let root = &self.tree.nodes[root_idx];
        result.total_bytes = root.bytes;
        result.total_files = root.files;
        result.kind_stats = KIND_ORDER
            .iter()
            .enumerate()
            .map(|(i, &kind)| KindStat {
                kind,
                bytes: root.kind_bytes[i],
                files: root.kind_files[i],
            })
            .collect();

        let ranked = collect_ranked_children(
            &self.tree,
            &self.store,
            root_idx,
            metric,
            &self.overlay,
            &self.added_by_dir,
        );
        result.top_children = ranked
            .iter()
            .take(8)
            .map(|&item| TopItem {
                name: item.name_str(&self.tree, &self.store, &self.overlay).to_string(),
                path: item.path_string(&self.tree, &self.store, &self.overlay),
                is_dir: item.is_dir(),
                kind: item.kind(&self.tree, &self.store, &self.overlay),
                bytes: item.bytes(&self.tree, &self.store, &self.overlay),
                files: item.files(&self.tree),
            })
            .collect();

        // 零值退化：全 0 字节只提前返回空布局，不产生 NaN/Infinity 坐标；
        // calibrating 始终来自快照真实状态，不在这里伪造。
        if metric == Metric::Bytes && root.bytes == 0 {
            return result;
        }
        if width <= 0.0 || height <= 0.0 {
            return result;
        }

        let opts = LayoutOptions::default();
        let area = Rect::new(0.0, 0.0, width, height);
        let max_depth = max_depth.clamp(1, 6);
        layout_children(
            &self.tree,
            &self.store,
            root_idx,
            area,
            0,
            max_depth,
            metric,
            &opts,
            &self.overlay,
            &self.added_by_dir,
            &mut result.tiles,
        );
        result
    }
}

#[derive(Clone, Copy)]
struct LayoutOptions {
    padding: f32,
    padding_outer: f32,
    min_tile: f32,
    max_children: usize,
    header: f32,
    header_inner: f32,
}

impl Default for LayoutOptions {
    fn default() -> Self {
        Self {
            padding: PADDING,
            padding_outer: PADDING_OUTER,
            min_tile: MIN_TILE,
            max_children: MAX_CHILDREN,
            header: HEADER,
            header_inner: HEADER_INNER,
        }
    }
}

fn header_band(rect: Rect, opts: &LayoutOptions, depth: u32) -> Option<Rect> {
    let height = if depth == 0 { opts.header } else { opts.header_inner };
    let body = rect.h - height;
    if rect.w < 44.0 || body < opts.min_tile * 3.0 {
        return None;
    }
    Some(Rect::new(rect.x, rect.y, rect.w, height))
}

#[allow(clippy::too_many_arguments)]
fn layout_children(
    tree: &AggregatedTree,
    store: &IndexStore,
    parent: usize,
    area: Rect,
    depth: u32,
    max_depth: u32,
    metric: Metric,
    opts: &LayoutOptions,
    overlay: &OverlaySnapshot,
    added_by_dir: &FxHashMap<String, Vec<u32>>,
    out: &mut Vec<Tile>,
) {
    if area.w <= 0.0 || area.h <= 0.0 {
        return;
    }
    let ranked = collect_ranked_children(tree, store, parent, metric, overlay, added_by_dir);
    if ranked.is_empty() {
        return;
    }

    let kept = ranked.len().min(opts.max_children);
    let mut slots: Vec<LayoutSlot> = ranked[..kept]
        .iter()
        .map(|&item| LayoutSlot {
            item: Some(item),
            bytes: item.bytes(tree, store, overlay),
            files: item.files(tree),
            others_count: 0,
        })
        .collect();
    let mut values: Vec<f64> = ranked[..kept]
        .iter()
        .map(|&item| item.value(tree, store, overlay, metric) as f64)
        .collect();
    if kept < ranked.len() {
        let tail = &ranked[kept..];
        let bytes: u64 = tail
            .iter()
            .map(|&item| item.bytes(tree, store, overlay))
            .fold(0u64, u64::saturating_add);
        let files: u64 = tail
            .iter()
            .map(|&item| item.files(tree))
            .fold(0u64, u64::saturating_add);
        let value: u64 = tail
            .iter()
            .map(|&item| item.value(tree, store, overlay, metric))
            .fold(0u64, u64::saturating_add);
        if value > 0 {
            // 尾部合并成一个 Others 槽位，不增加新的树节点、不复制聚合树。
            slots.push(LayoutSlot {
                item: None,
                bytes,
                files,
                others_count: u32::try_from(tail.len()).unwrap_or(u32::MAX),
            });
            values.push(value as f64);
        }
    }
    let rects = squarify(&values, area);
    emit_tiles(
        tree,
        store,
        parent,
        &slots,
        &rects,
        depth,
        max_depth,
        metric,
        opts,
        overlay,
        added_by_dir,
        out,
    );
}

/// 一个参与 squarify 的槽位：真实目录/文件子项或合并后的 Others。
#[derive(Clone, Copy)]
struct LayoutSlot {
    item: Option<ChildItem>,
    bytes: u64,
    files: u64,
    others_count: u32,
}

/// 把 squarify 的矩形映射到瓦片。
#[allow(clippy::too_many_arguments)]
fn emit_tiles(
    tree: &AggregatedTree,
    store: &IndexStore,
    parent: usize,
    slots: &[LayoutSlot],
    rects: &[Rect],
    depth: u32,
    max_depth: u32,
    metric: Metric,
    opts: &LayoutOptions,
    overlay: &OverlaySnapshot,
    added_by_dir: &FxHashMap<String, Vec<u32>>,
    out: &mut Vec<Tile>,
) {
    let parent_path = tree.nodes[parent].path_str(store).to_string();
    let padding = if depth == 0 { opts.padding_outer } else { opts.padding };
    for (slot, raw) in rects.iter().enumerate() {
        let rect = raw.inset(padding);
        if rect.w < opts.min_tile || rect.h < opts.min_tile {
            continue;
        }
        let Some(layout_slot) = slots.get(slot) else {
            continue;
        };
        let Some(child) = layout_slot.item else {
            out.push(Tile {
                id: format!("{}::others", parent_path),
                name: format!("其余 {} 项", layout_slot.others_count),
                path: parent_path.clone(),
                parent_path: parent_path.clone(),
                is_dir: false,
                is_others: true,
                others_count: layout_slot.others_count,
                kind: KIND_OTHER,
                bytes: layout_slot.bytes,
                files: layout_slot.files,
                depth,
                subdivided: false,
                rect,
                header: None,
            });
            continue;
        };
        let is_dir = child.is_dir();
        let subdividable = is_dir && depth + 1 < max_depth;
        let header = if subdividable {
            header_band(rect, opts, depth)
        } else {
            None
        };
        let path = child.path_string(tree, store, overlay);
        let name = child.name_str(tree, store, overlay).to_string();
        out.push(Tile {
            id: path.clone(),
            name,
            path,
            parent_path: parent_path.clone(),
            is_dir,
            is_others: false,
            others_count: 0,
            kind: child.kind(tree, store, overlay),
            bytes: layout_slot.bytes,
            files: layout_slot.files,
            depth,
            subdivided: header.is_some(),
            rect,
            header,
        });
        if let (Some(header), ChildItem::Dir(dir_idx)) = (header, child) {
            let body = Rect::new(
                rect.x,
                header.bottom(),
                rect.w,
                rect.bottom() - header.bottom(),
            );
            layout_children(
                tree,
                store,
                dir_idx as usize,
                body,
                depth + 1,
                max_depth,
                metric,
                opts,
                overlay,
                added_by_dir,
                out,
            );
        }
    }
}

/// Bruls / Huizing / van Wijk Squarified 布局。
///
/// 输入值全部为正；返回顺序与 `values` 一致。移植自 disktree（MIT，见文件头）。
pub fn squarify(values: &[f64], area: Rect) -> Vec<Rect> {
    let mut rects = vec![Rect::default(); values.len()];
    let total: f64 = values.iter().filter(|v| **v > 0.0).sum();
    if total <= 0.0 || area.w <= 0.0 || area.h <= 0.0 {
        return rects;
    }

    let mut order: Vec<usize> = (0..values.len()).filter(|&i| values[i] > 0.0).collect();
    order.sort_by(|&a, &b| values[b].total_cmp(&values[a]));
    let scale = f64::from(area.w) * f64::from(area.h) / total;
    let areas: Vec<f64> = order.iter().map(|&i| values[i] * scale).collect();

    let mut free = area;
    let mut start = 0;
    while start < areas.len() {
        let side = f64::from(free.w.min(free.h));
        let mut end = start + 1;
        let mut row_sum = areas[start];
        let mut row_worst = worst_ratio(&areas[start..end], row_sum, side);
        while end < areas.len() {
            let candidate_sum = row_sum + areas[end];
            let candidate_worst = worst_ratio(&areas[start..=end], candidate_sum, side);
            if candidate_worst > row_worst {
                break;
            }
            row_sum = candidate_sum;
            row_worst = candidate_worst;
            end += 1;
        }
        if free.w >= free.h {
            let strip_w = (row_sum / f64::from(free.h)).min(f64::from(free.w)) as f32;
            let mut y = free.y;
            for i in start..end {
                let height = if strip_w > 0.0 {
                    (areas[i] / f64::from(strip_w)).min(f64::from(free.bottom() - y)).max(0.0) as f32
                } else {
                    0.0
                };
                rects[order[i]] = Rect::new(free.x, y, strip_w, height);
                y += height;
            }
            free.x += strip_w;
            free.w -= strip_w;
        } else {
            let strip_h = (row_sum / f64::from(free.w)).min(f64::from(free.h)) as f32;
            let mut x = free.x;
            for i in start..end {
                let width = if strip_h > 0.0 {
                    (areas[i] / f64::from(strip_h)).min(f64::from(free.right() - x)).max(0.0) as f32
                } else {
                    0.0
                };
                rects[order[i]] = Rect::new(x, free.y, width, strip_h);
                x += width;
            }
            free.y += strip_h;
            free.h -= strip_h;
        }
        start = end;
    }
    rects
}

fn worst_ratio(areas: &[f64], row_sum: f64, side: f64) -> f64 {
    if row_sum <= 0.0 || side <= 0.0 {
        return f64::INFINITY;
    }
    let thickness = row_sum / side;
    areas.iter().fold(0.0_f64, |worst, area| {
        if *area <= 0.0 || thickness <= 0.0 {
            return worst;
        }
        let other = area / thickness;
        worst.max((thickness / other).max(other / thickness))
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::IndexBuilder;

    fn store_from(entries: &[(&str, u32, u64)]) -> Arc<IndexStore> {
        let mut b = IndexBuilder::with_capacity(entries.len());
        for (path, kind, size) in entries {
            b.push_path(path, *kind, *size, 0);
        }
        Arc::new(b.finish())
    }

    fn cache(store: &Arc<IndexStore>, roots: &[&str]) -> TreemapCache {
        let owned: Vec<String> = roots.iter().map(|s| s.to_string()).collect();
        let key = CacheKey::synthetic(1, &owned, 0, true);
        TreemapCache::build(Arc::clone(store), &owned, key)
    }

    fn assert_finite(tiles: &[Tile], width: f32, height: f32) {
        for tile in tiles {
            for v in [tile.rect.x, tile.rect.y, tile.rect.w, tile.rect.h] {
                assert!(v.is_finite(), "non-finite rect coordinate");
                assert!(v >= -0.01, "negative rect coordinate: {v}");
            }
            assert!(tile.rect.right() <= width + 0.01, "tile overflows viewport");
            assert!(tile.rect.bottom() <= height + 0.01, "tile overflows viewport");
            if let Some(h) = tile.header {
                assert!(h.h > 0.0 && h.bottom() <= tile.rect.bottom() + 0.01);
            }
        }
    }

    #[test]
    fn squarify_covers_area_without_overflow() {
        let area = Rect::new(0.0, 0.0, 800.0, 500.0);
        let rects = squarify(&[40.0, 30.0, 20.0, 5.0, 3.0, 2.0], area);
        let covered: f32 = rects.iter().map(Rect::area).sum();
        assert!((covered - area.area()).abs() < 1.0, "covered {covered}");
        for rect in &rects {
            assert!(rect.x >= -0.01 && rect.y >= -0.01);
            assert!(rect.right() <= area.right() + 0.01);
            assert!(rect.bottom() <= area.bottom() + 0.01);
        }
        let degenerate = squarify(&[0.0, 0.0], area);
        assert!(degenerate.iter().all(|r| r.area() == 0.0));
    }

    #[test]
    fn others_merges_tail_and_keeps_area() {
        let entries: Vec<(String, u32, u64)> = (0..10)
            .map(|i| (format!("/a/f{i}.bin"), KIND_OTHER, (10 - i) * 10))
            .collect();
        let refs: Vec<(&str, u32, u64)> = entries
            .iter()
            .map(|(p, k, s)| (p.as_str(), *k, *s))
            .collect();
        let store = store_from(&refs);
        let c = cache(&store, &["/a"]);
        // max_children = 4：尾 6 项应合成单个 Others，面积不丢。
        let mut opts = LayoutOptions::default();
        opts.max_children = 4;
        opts.padding = 0.0;
        opts.padding_outer = 0.0;
        let mut tiles = Vec::new();
        let parent_idx = c.tree.find_dir(&c.store, "/a").unwrap() as usize;
        layout_children(
            &c.tree,
            &c.store,
            parent_idx,
            Rect::new(0.0, 0.0, 400.0, 400.0),
            0,
            1,
            Metric::Bytes,
            &opts,
            &c.overlay,
            &c.added_by_dir,
            &mut tiles,
        );
        let others: Vec<&Tile> = tiles.iter().filter(|t| t.is_others).collect();
        assert_eq!(others.len(), 1);
        assert_eq!(others[0].others_count, 6);
        assert_eq!(others[0].bytes, 210); // 60+50+40+30+20+10
        assert_eq!(tiles.len(), 5);
        let covered: f32 = tiles.iter().map(|t| t.rect.area()).sum();
        assert!((covered - 160_000.0).abs() < 1.0, "covered {covered}");
    }

    #[test]
    fn zero_bytes_only_skips_tiles_and_passes_through_calibrating() {
        let store = store_from(&[
            ("/a/a.txt", KIND_DOCUMENT, 0),
            ("/a/sub/b.png", KIND_IMAGE, 0),
        ]);
        let roots = vec!["/a".to_string()];

        // 校准已结束：全 0 字节只返回空 tiles，绝不伪造 calibrating=true。
        let done = TreemapCache::build(
            Arc::clone(&store),
            &roots,
            CacheKey::synthetic(1, &roots, 0, true),
        );
        let result = done.layout("", 800.0, 600.0, 3, Metric::Bytes);
        assert!(!result.calibrating);
        assert_eq!(result.total_bytes, 0);
        assert!(result.tiles.is_empty());
        assert_eq!(result.total_files, 2);

        // 校准确实在跑：透传 true，且 Files 度量仍可正常出图。
        let active = TreemapCache::build(
            Arc::clone(&store),
            &roots,
            CacheKey::synthetic(1, &roots, 0, false),
        );
        let bytes = active.layout("", 800.0, 600.0, 3, Metric::Bytes);
        assert!(bytes.calibrating);
        assert!(bytes.tiles.is_empty());
        let files = active.layout("", 800.0, 600.0, 3, Metric::Files);
        assert!(files.calibrating);
        assert!(!files.tiles.is_empty());
        assert_finite(&files.tiles, 800.0, 600.0);
    }

    #[test]
    fn layout_normalizes_non_empty_root_path() {
        let store = store_from(&[( "/a/one.txt", KIND_DOCUMENT, 10)]);
        let c = cache(&store, &["/a"]);
        let trailing = c.layout("/a/", 800.0, 600.0, 3, Metric::Bytes);
        let plain = c.layout("/a", 800.0, 600.0, 3, Metric::Bytes);
        assert_eq!(trailing.root_path, "/a");
        assert_eq!(trailing.root_name, "a");
        assert_eq!(trailing.total_bytes, plain.total_bytes);
        assert_eq!(trailing.tiles.len(), plain.tiles.len());
        assert_eq!(trailing.tiles[0].id, plain.tiles[0].id);
    }

    #[test]
    fn multi_root_aggregation_and_directory_size_not_double_counted() {
        let store = store_from(&[
            ("/a", KIND_FOLDER, 999_999),
            ("/a/one.txt", KIND_DOCUMENT, 100),
            ("/a/sub", KIND_FOLDER, 888_888),
            ("/a/sub/two.png", KIND_IMAGE, 200),
            ("/b/three.rs", KIND_CODE, 300),
            ("/outside/x.txt", KIND_DOCUMENT, 400),
        ]);
        let c = cache(&store, &["/a", "/b"]);
        assert_eq!(c.tree.nodes[0].child_dirs.len(), 2);
        assert_eq!(c.tree.nodes[0].bytes, 600);
        assert_eq!(c.tree.nodes[0].files, 3);
        let a = c.tree.find_dir(&c.store, "/a").unwrap() as usize;
        assert_eq!(c.tree.nodes[a].bytes, 300, "目录自身 size 不得计入");
        assert_eq!(c.tree.nodes[a].child_dirs.len(), 1);
        assert!(c.tree.find_dir(&c.store, "/outside").is_none());

        // 嵌套根只保留浅根，避免重复挂树。
        let nested = cache(&store, &["/a/sub", "/a"]);
        assert_eq!(nested.tree.nodes[0].child_dirs.len(), 1);
        assert_eq!(
            nested.tree.nodes[nested.tree.find_dir(&nested.store, "/a").unwrap() as usize].parent,
            0
        );
    }

    #[test]
    fn cache_key_invalidates_on_generation_meta_and_roots() {
        let roots = vec!["/a".to_string()];
        let base = CacheKey::synthetic(7, &roots, 0, false);
        assert_eq!(base, CacheKey::synthetic(7, &roots, 255, false));
        assert_ne!(base, CacheKey::synthetic(7, &roots, 256, false));
        assert_ne!(base, CacheKey::synthetic(8, &roots, 0, false));
        assert_ne!(base, CacheKey::synthetic(7, &roots, 0, true));
        assert_ne!(base, CacheKey::synthetic(7, &["/b".to_string()], 0, false));

        let store = store_from(&[("/a/f.txt", KIND_DOCUMENT, 10)]);
        let c = TreemapCache::build(Arc::clone(&store), &roots, base);
        assert!(c.is_fresh(base));
        assert!(!c.is_fresh(CacheKey::synthetic(7, &roots, 256, false)));
    }

    #[test]
    fn treemap_tree_memory_stays_tiny_for_200k_files() {
        // 模拟 200,000 文件分布在 4,000 个目录下（等价 120 万文件 / 2.4 万目录的 1/6 规模）
        let mut b = IndexBuilder::with_capacity(200_000);
        for d in 0..4_000u32 {
            let dir = format!("/storage/Users/currentUser/Documents/proj_{}/sub_{}", d / 50, d % 50);
            for f in 0..50u32 {
                let p = format!("{dir}/file_{f}.dat");
                b.push_path(&p, KIND_DOCUMENT, 1024, 0);
            }
        }
        let store = Arc::new(b.finish());
        let c = cache(&store, &["/storage/Users/currentUser/Documents"]);
        let bytes = c.tree.approx_heap_bytes();
        assert_eq!(c.tree.nodes[0].files, 200_000);
        assert!(
            bytes < 4 * 1024 * 1024,
            "200k-file Treemap AggregatedTree should use < 4 MB (got {} bytes)",
            bytes
        );
    }

    #[test]
    fn layout_respects_depth_and_header_band() {
        let store = store_from(&[
            ("/a/big/one.txt", KIND_DOCUMENT, 100),
            ("/a/big/two.txt", KIND_DOCUMENT, 50),
            ("/a/small.txt", KIND_DOCUMENT, 10),
        ]);
        let c = cache(&store, &["/a"]);
        let shallow = c.layout("/a", 800.0, 600.0, 1, Metric::Bytes);
        assert_eq!(shallow.tiles.len(), 2);
        assert!(shallow.tiles.iter().all(|t| !t.subdivided));

        let deep = c.layout("/a", 800.0, 600.0, 3, Metric::Bytes);
        let parent = deep.tiles.iter().find(|t| t.path == "/a/big").unwrap();
        assert!(parent.subdivided);
        let header = parent.header.unwrap();
        assert_eq!(header.y, parent.rect.y);
        for tile in deep.tiles.iter().filter(|t| t.parent_path == "/a/big") {
            assert!(tile.rect.y >= header.bottom() - 0.01, "child overlaps header");
        }
        assert_finite(&deep.tiles, 800.0, 600.0);
    }

    fn cache_with_overlay(
        store: &Arc<IndexStore>,
        roots: &[&str],
        overlay: &Overlay,
    ) -> TreemapCache {
        let owned: Vec<String> = roots.iter().map(|s| s.to_string()).collect();
        let mut key = CacheKey::synthetic(1, &owned, 0, true);
        key.overlay_seq = overlay.seq();
        TreemapCache::build_with_overlay(Arc::clone(store), &owned, key, Some(overlay))
    }

    /// P2-07：Overlay 新增/覆盖/删除/删除目录必须全部正确反映到 Treemap 聚合与瓦片。
    #[test]
    fn overlay_added_entries_and_tombstones_are_reflected_in_treemap() {
        let store = store_from(&[
            ("/a/keep.txt", KIND_DOCUMENT, 100),
            ("/a/updated.txt", KIND_DOCUMENT, 50),
            ("/a/gone.txt", KIND_DOCUMENT, 30),
            ("/a/tree", KIND_FOLDER, 0),
            ("/a/tree/old.pdf", KIND_DOCUMENT, 40),
            ("/a/tree/deep", KIND_FOLDER, 0),
            ("/a/tree/deep/old2.pdf", KIND_DOCUMENT, 20),
        ]);
        let mut ov = Overlay::new();
        ov.record_added("/a/new.png".to_string(), KIND_IMAGE, 250, 100);
        // 覆盖主索引已有路径：旧值 50 必须被 500 替换而不是叠加。
        ov.record_added("/a/updated.txt".to_string(), KIND_DOCUMENT, 500, 100);
        ov.record_added("/a/newdir".to_string(), KIND_FOLDER, 0, 100);
        ov.record_added("/a/newdir/inside.pdf".to_string(), KIND_DOCUMENT, 60, 100);
        ov.record_removed("/a/gone.txt");
        ov.record_removed_dir("/a/tree");

        let c = cache_with_overlay(&store, &["/a"], &ov);
        let root = c.layout("", 800.0, 600.0, 4, Metric::Bytes);
        assert_eq!(root.total_bytes, 100 + 500 + 250 + 60, "overlay add/override/remove bytes");
        assert_eq!(root.total_files, 4);
        let a = c.layout("/a", 800.0, 600.0, 4, Metric::Bytes);
        assert_eq!(a.total_bytes, 910);
        assert_eq!(a.total_files, 4);
        let paths: Vec<&str> = a.tiles.iter().map(|t| t.path.as_str()).collect();
        assert!(paths.contains(&"/a/new.png"), "added file tile missing: {paths:?}");
        assert!(paths.contains(&"/a/newdir"), "added folder tile missing: {paths:?}");
        assert!(paths.contains(&"/a/newdir/inside.pdf"), "added child tile missing: {paths:?}");
        assert!(paths.contains(&"/a/updated.txt"), "overridden store file tile missing");
        assert!(!paths.iter().any(|p| p.starts_with("/a/tree")), "removed dir subtree leaked: {paths:?}");
        assert!(!paths.contains(&"/a/gone.txt"), "removed exact file leaked");
        let updated = a.tiles.iter().find(|t| t.path == "/a/updated.txt").unwrap();
        assert_eq!(updated.bytes, 500, "overridden store value must not double count");
        assert_finite(&a.tiles, 800.0, 600.0);
    }

    /// P1-03/P1-04：重建同名目录后 Treemap 只显示新子项，旧子孙不再出现。
    #[test]
    fn overlay_recreated_dir_hides_old_descendants_in_treemap() {
        let store = store_from(&[
            ("/a/sub", KIND_FOLDER, 0),
            ("/a/sub/old.pdf", KIND_DOCUMENT, 40),
            ("/a/sub/deep", KIND_FOLDER, 0),
            ("/a/sub/deep/old2.pdf", KIND_DOCUMENT, 20),
        ]);
        let mut ov = Overlay::new();
        ov.record_removed_dir("/a/sub");
        ov.record_added("/a/sub".to_string(), KIND_FOLDER, 0, 100);
        ov.record_added("/a/sub/new.pdf".to_string(), KIND_DOCUMENT, 70, 100);

        let c = cache_with_overlay(&store, &["/a"], &ov);
        let result = c.layout("/a", 800.0, 600.0, 4, Metric::Bytes);
        assert_eq!(result.total_bytes, 70);
        assert_eq!(result.total_files, 1);
        let paths: Vec<&str> = result.tiles.iter().map(|t| t.path.as_str()).collect();
        assert!(paths.contains(&"/a/sub"), "recreated dir should be visible");
        assert!(paths.contains(&"/a/sub/new.pdf"));
        assert!(!paths.contains(&"/a/sub/old.pdf"));
        assert!(!paths.contains(&"/a/sub/deep"));
        assert!(!paths.contains(&"/a/sub/deep/old2.pdf"));

        // 仅删除目录（无 added 覆盖）时整棵子树从 Treemap 消失。
        let mut removed_only = Overlay::new();
        removed_only.record_removed_dir("/a/sub");
        let c2 = cache_with_overlay(&store, &["/a"], &removed_only);
        let empty = c2.layout("/a", 800.0, 600.0, 4, Metric::Bytes);
        assert_eq!(empty.total_bytes, 0);
        assert_eq!(empty.total_files, 0);
        assert!(empty.tiles.is_empty());
    }
}
