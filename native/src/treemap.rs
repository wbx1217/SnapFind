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
use crate::model::{join_dir_name, split_parent_name, IndexStore};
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
        }
    }
}

pub fn make_cache_key(
    store: &Arc<IndexStore>,
    generation: u64,
    snapshot: &IndexSnapshot,
    roots: &[String],
) -> CacheKey {
    CacheKey {
        store_ptr: Arc::as_ptr(store) as u64,
        generation,
        roots_hash: hash_roots(roots),
        meta_bucket: (snapshot.meta_done / META_DONE_STEP) as u32,
        calibration_done: !snapshot.calibrating,
    }
}

/// 聚合树节点。目录的 `bytes/files/kind_*` 是所有子孙文件的合计，
/// 绝不包含目录条目自身的 st_size。
struct TreeNode {
    path: String,
    name: String,
    parent: usize,
    is_dir: bool,
    kind: u32,
    bytes: u64,
    files: u64,
    kind_bytes: [u64; KIND_SLOTS],
    kind_files: [u64; KIND_SLOTS],
    children: Vec<usize>,
}

impl TreeNode {
    fn dir(path: &str) -> Self {
        let (_, name) = split_parent_name(path);
        Self {
            path: path.to_string(),
            name: if name.is_empty() {
                path.to_string()
            } else {
                name.to_string()
            },
            parent: usize::MAX,
            is_dir: true,
            kind: KIND_FOLDER,
            bytes: 0,
            files: 0,
            kind_bytes: [0; KIND_SLOTS],
            kind_files: [0; KIND_SLOTS],
            children: Vec::new(),
        }
    }

    fn file(path: &str, name: &str, parent: usize, kind: u32, bytes: u64) -> Self {
        let mut kind_bytes = [0u64; KIND_SLOTS];
        let mut kind_files = [0u64; KIND_SLOTS];
        let slot = kind_slot(kind);
        kind_bytes[slot] = bytes;
        kind_files[slot] = 1;
        Self {
            path: path.to_string(),
            name: name.to_string(),
            parent,
            is_dir: false,
            kind,
            bytes,
            files: 1,
            kind_bytes,
            kind_files,
            children: Vec::new(),
        }
    }

    fn add_to_ancestor(&mut self, bytes: u64, kind: u32) {
        self.bytes = self.bytes.saturating_add(bytes);
        self.files = self.files.saturating_add(1);
        let slot = kind_slot(kind);
        self.kind_bytes[slot] = self.kind_bytes[slot].saturating_add(bytes);
        self.kind_files[slot] = self.kind_files[slot].saturating_add(1);
    }

    /// 主类型：先按字节取最大；全零（校准初期）退化到文件数，仍全零则用 Other。
    fn dominant_kind(&self) -> u32 {
        if !self.is_dir {
            return self.kind;
        }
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

    fn value(&self, metric: Metric) -> u64 {
        match metric {
            Metric::Bytes => self.bytes,
            Metric::Files => self.files,
        }
    }
}

/// 一次扫描代内的不可变聚合树。缓存命中时 layout 只遍历可见节点。
struct AggregatedTree {
    nodes: Vec<TreeNode>,
    by_path: FxHashMap<String, usize>,
    root_indices: Vec<usize>,
}

impl AggregatedTree {
    fn new() -> Self {
        Self {
            nodes: vec![TreeNode {
                path: String::new(),
                name: "全部目录".to_string(),
                parent: usize::MAX,
                is_dir: true,
                kind: KIND_FOLDER,
                bytes: 0,
                files: 0,
                kind_bytes: [0; KIND_SLOTS],
                kind_files: [0; KIND_SLOTS],
                children: Vec::new(),
            }],
            by_path: FxHashMap::default(),
            root_indices: Vec::new(),
        }
    }

    /// 确保目录节点存在，并沿路径建立父链。返回值永不为 0（空串表示虚拟根）。
    fn ensure_dir(&mut self, path: &str) -> usize {
        if path.is_empty() {
            return 0;
        }
        if let Some(&idx) = self.by_path.get(path) {
            return idx;
        }
        let mut chain: Vec<String> = Vec::new();
        let mut cursor = path;
        let mut anchor = usize::MAX;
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
            let idx = self.nodes.len();
            let mut node = TreeNode::dir(ancestor);
            node.parent = parent_idx;
            self.nodes.push(node);
            self.by_path.insert(ancestor.clone(), idx);
            if parent_idx != usize::MAX {
                self.nodes[parent_idx].children.push(idx);
            }
            parent_idx = idx;
        }
        self.by_path[path]
    }

    fn add_file(&mut self, path: String, name: &str, parent: usize, kind: u32, bytes: u64) {
        let idx = self.nodes.len();
        self.nodes.push(TreeNode::file(&path, name, parent, kind, bytes));
        self.nodes[parent].children.push(idx);
    }

    /// 把文件的体积/类型向上汇总到所有祖先（含所在目录与扫描根），不含虚拟根。
    fn accumulate_up(&mut self, parent: usize, bytes: u64, kind: u32) {
        let mut cursor = parent;
        while cursor != usize::MAX && cursor != 0 {
            self.nodes[cursor].add_to_ancestor(bytes, kind);
            cursor = self.nodes[cursor].parent;
        }
    }

    /// 把选中的扫描根挂到虚拟根下；被更浅根覆盖的子根已在调用方剔除。
    fn attach_roots(&mut self) {
        for &idx in &self.root_indices {
            let old = self.nodes[idx].parent;
            if old != usize::MAX && old != 0 {
                self.nodes[old].children.retain(|c| *c != idx);
            }
            self.nodes[idx].parent = 0;
            self.nodes[0].children.push(idx);
        }
        // 虚拟根的总量 = 各扫描根之和（根级节点已包含全部子孙）。
        for &idx in &self.root_indices {
            let (bytes, files, kind_bytes, kind_files) = {
                let n = &self.nodes[idx];
                (n.bytes, n.files, n.kind_bytes, n.kind_files)
            };
            let root = &mut self.nodes[0];
            root.bytes = root.bytes.saturating_add(bytes);
            root.files = root.files.saturating_add(files);
            for i in 0..KIND_SLOTS {
                root.kind_bytes[i] = root.kind_bytes[i].saturating_add(kind_bytes[i]);
                root.kind_files[i] = root.kind_files[i].saturating_add(kind_files[i]);
            }
        }
    }
}

fn build_tree(store: &IndexStore, roots: &[String]) -> AggregatedTree {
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

    let mut tree = AggregatedTree::new();
    let existing: Vec<String> = selected
        .iter()
        .filter(|root| {
            store.dir_id_of(root).is_some()
                || store
                    .dirs
                    .iter()
                    .any(|dir| is_same_or_under(dir.as_ref(), root))
        })
        .cloned()
        .collect();
    for root in &existing {
        let idx = tree.ensure_dir(root);
        tree.root_indices.push(idx);
    }

    for idx in 0..store.len() {
        let entry = &store.entries[idx];
        let parent_path = store.dir_path(entry.parent_id);
        if !existing.iter().any(|root| is_same_or_under(parent_path, root)) {
            continue;
        }
        let parent = tree.ensure_dir(parent_path);
        let kind = u32::from(entry.kind);
        if kind == KIND_FOLDER {
            // 目录条目只用于还原层级；其 st_size 不是文件内容，绝不累加。
            let full = store.full_path(idx);
            tree.ensure_dir(&full);
            continue;
        }
        let (bytes, _) = store.metas[idx].load();
        let name = store.name(idx).to_string();
        let path = join_dir_name(parent_path, &name);
        tree.add_file(path, &name, parent, kind, bytes);
        tree.accumulate_up(parent, bytes, kind);
    }
    tree.attach_roots();
    tree
}

/// 聚合树缓存：仅在扫描代次 / 校准进度 / 根目录集合变化时重建。
pub struct TreemapCache {
    key: CacheKey,
    tree: AggregatedTree,
    /// 来自同一次快照的真实校准状态；布局只透传，不根据字节数伪造。
    calibrating: bool,
}

impl TreemapCache {
    pub fn build(store: &IndexStore, roots: &[String], key: CacheKey) -> Self {
        Self {
            key,
            tree: build_tree(store, roots),
            calibrating: !key.calibration_done,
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
            0
        } else {
            match self.tree.by_path.get(root_path) {
                Some(&idx) if self.tree.nodes[idx].is_dir => idx,
                _ => return result,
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

        let mut ranked: Vec<usize> = root
            .children
            .iter()
            .copied()
            .filter(|&i| self.tree.nodes[i].value(metric) > 0)
            .collect();
        ranked.sort_by(|&a, &b| {
            self.tree.nodes[b]
                .value(metric)
                .cmp(&self.tree.nodes[a].value(metric))
                .then_with(|| self.tree.nodes[a].path.cmp(&self.tree.nodes[b].path))
        });
        result.top_children = ranked
            .iter()
            .take(8)
            .map(|&i| {
                let child = &self.tree.nodes[i];
                TopItem {
                    name: child.name.clone(),
                    path: child.path.clone(),
                    is_dir: child.is_dir,
                    kind: child.dominant_kind(),
                    bytes: child.bytes,
                    files: child.files,
                }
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
        let max_depth = max_depth.clamp(1, 4);
        layout_children(&self.tree, root_idx, area, 0, max_depth, metric, &opts, &mut result.tiles);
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

fn layout_children(
    tree: &AggregatedTree,
    parent: usize,
    area: Rect,
    depth: u32,
    max_depth: u32,
    metric: Metric,
    opts: &LayoutOptions,
    out: &mut Vec<Tile>,
) {
    if area.w <= 0.0 || area.h <= 0.0 {
        return;
    }
    let mut ranked: Vec<usize> = tree.nodes[parent]
        .children
        .iter()
        .copied()
        .filter(|&i| tree.nodes[i].value(metric) > 0)
        .collect();
    if ranked.is_empty() {
        return;
    }
    ranked.sort_by(|&a, &b| {
        tree.nodes[b]
            .value(metric)
            .cmp(&tree.nodes[a].value(metric))
            .then_with(|| tree.nodes[a].path.cmp(&tree.nodes[b].path))
    });

    let kept = ranked.len().min(opts.max_children);
    let mut slots: Vec<LayoutSlot> = ranked[..kept]
        .iter()
        .map(|&i| LayoutSlot {
            node: Some(i),
            bytes: tree.nodes[i].bytes,
            files: tree.nodes[i].files,
            others_count: 0,
        })
        .collect();
    let mut values: Vec<f64> = ranked[..kept]
        .iter()
        .map(|&i| tree.nodes[i].value(metric) as f64)
        .collect();
    if kept < ranked.len() {
        let tail = &ranked[kept..];
        let bytes: u64 = tail
            .iter()
            .map(|&i| tree.nodes[i].bytes)
            .fold(0u64, u64::saturating_add);
        let files: u64 = tail
            .iter()
            .map(|&i| tree.nodes[i].files)
            .fold(0u64, u64::saturating_add);
        let value: u64 = tail
            .iter()
            .map(|&i| tree.nodes[i].value(metric))
            .fold(0u64, u64::saturating_add);
        if value > 0 {
            // 尾部合并成一个 Others 槽位，不增加新的树节点、不复制聚合树。
            slots.push(LayoutSlot {
                node: None,
                bytes,
                files,
                others_count: u32::try_from(tail.len()).unwrap_or(u32::MAX),
            });
            values.push(value as f64);
        }
    }
    let rects = squarify(&values, area);
    emit_tiles(tree, parent, &slots, &rects, depth, max_depth, metric, opts, out);
}

/// 一个参与 squarify 的槽位：真实节点或合并后的 Others。
#[derive(Clone, Copy)]
struct LayoutSlot {
    node: Option<usize>,
    bytes: u64,
    files: u64,
    others_count: u32,
}

/// 把 squarify 的矩形映射到瓦片。
#[allow(clippy::too_many_arguments)]
fn emit_tiles(
    tree: &AggregatedTree,
    parent: usize,
    slots: &[LayoutSlot],
    rects: &[Rect],
    depth: u32,
    max_depth: u32,
    metric: Metric,
    opts: &LayoutOptions,
    out: &mut Vec<Tile>,
) {
    let parent_path = tree.nodes[parent].path.clone();
    let padding = if depth == 0 { opts.padding_outer } else { opts.padding };
    for (slot, raw) in rects.iter().enumerate() {
        let rect = raw.inset(padding);
        if rect.w < opts.min_tile || rect.h < opts.min_tile {
            continue;
        }
        let Some(layout_slot) = slots.get(slot) else {
            continue;
        };
        let Some(idx) = layout_slot.node else {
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
        let node = &tree.nodes[idx];
        let subdividable = node.is_dir && depth + 1 < max_depth;
        let header = if subdividable {
            header_band(rect, opts, depth)
        } else {
            None
        };
        out.push(Tile {
            id: node.path.clone(),
            name: node.name.clone(),
            path: node.path.clone(),
            parent_path: parent_path.clone(),
            is_dir: node.is_dir,
            is_others: false,
            others_count: 0,
            kind: node.dominant_kind(),
            bytes: node.bytes,
            files: node.files,
            depth,
            subdivided: header.is_some(),
            rect,
            header,
        });
        if let Some(header) = header {
            let body = Rect::new(
                rect.x,
                header.bottom(),
                rect.w,
                rect.bottom() - header.bottom(),
            );
            layout_children(tree, idx, body, depth + 1, max_depth, metric, opts, out);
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

    fn store_from(entries: &[(&str, u32, u64)]) -> IndexStore {
        let mut b = IndexBuilder::with_capacity(entries.len());
        for (path, kind, size) in entries {
            b.push_path(path, *kind, *size, 0);
        }
        b.finish()
    }

    fn cache(store: &IndexStore, roots: &[&str]) -> TreemapCache {
        let owned: Vec<String> = roots.iter().map(|s| s.to_string()).collect();
        let key = CacheKey::synthetic(1, &owned, 0, true);
        TreemapCache::build(store, &owned, key)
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
        let parent_idx = c.tree.by_path["/a"];
        layout_children(
            &c.tree,
            parent_idx,
            Rect::new(0.0, 0.0, 400.0, 400.0),
            0,
            1,
            Metric::Bytes,
            &opts,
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
            &store,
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
            &store,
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
        assert_eq!(c.tree.nodes[0].children.len(), 2);
        assert_eq!(c.tree.nodes[0].bytes, 600);
        assert_eq!(c.tree.nodes[0].files, 3);
        let a = c.tree.by_path["/a"];
        assert_eq!(c.tree.nodes[a].bytes, 300, "目录自身 size 不得计入");
        assert_eq!(c.tree.nodes[a].children.len(), 2);
        assert!(c.tree.by_path.get("/outside").is_none());

        // 嵌套根只保留浅根，避免重复挂树。
        let nested = cache(&store, &["/a/sub", "/a"]);
        assert_eq!(nested.tree.nodes[0].children.len(), 1);
        assert_eq!(nested.tree.nodes[nested.tree.by_path["/a"]].parent, 0);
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
        let c = TreemapCache::build(&store, &roots, base);
        assert!(c.is_fresh(base));
        assert!(!c.is_fresh(CacheKey::synthetic(7, &roots, 256, false)));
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
}
