use crate::file_kind::{KIND_ALL, KIND_FOLDER};
use crate::fuzzy::{fuzzy_score_only, fuzzy_utf16_ranges};
use crate::model::{char_mask, IndexStore, MatchRange, SearchHit};
use crate::overlay::{Overlay, OverlayEntry};
use crate::pinyin::{match_token_in_name, match_token_in_spellings, pinyin_match_byte_spans};
use crate::query_parser::{
    dir_tokens_match, parse_query, path_is_under_prefix, ItemKindFilter, ParsedQuery, SearchMode,
};
use crate::rank::{classify_primary, path_bonus, MatchClass, RankContext};
use crate::text::byte_span_to_utf16;
use memchr::{memchr, memmem};
use rustc_hash::{FxHashMap, FxHashSet};
use std::cmp::Ordering;
use std::collections::BinaryHeap;

pub const CHUNK_SIZE: usize = 16_384;
pub const MAX_NARROW_IDS: usize = 100_000;
/// 仅当全部搜索词有效字符数 <= SHORT_TERM 时，采样判断唯一名第一遍是否划算。
const SHORT_TERM: usize = 2;
/// 采样唯一名数量上限（约 20 µs 级别）。
const SAMPLE_NAMES: usize = 4096;
/// 掩码通过率达到 BROAD_SHARE / BROAD_OF（50%）时跳过唯一名第一遍，改为直接逐条评估。
const BROAD_SHARE: usize = 8;
const BROAD_OF: usize = 16;

#[cfg(test)]
thread_local! {
    /// 单测可强制开启/关闭唯一名第一遍，以验证两条路径在结果与排序上完全等价。
    static FORCE_FIRST_PASS: std::cell::Cell<Option<bool>> = const { std::cell::Cell::new(None) };
}

/// 采样判断「唯一名第一遍」是否划算：
/// 当查询仅含 1~2 字符短词且大多数唯一名都能通过字符掩码时（如单字母 `a` / `e`），
/// 跳过整池 `Dense` 表分配与第一遍遍历，改为在阶段二逐条直接求值，减少内存分配与耗时。
fn first_pass_pays(store: &IndexStore, prepared: &[PreparedToken<'_>], unique_count: usize) -> bool {
    #[cfg(test)]
    if let Some(forced) = FORCE_FIRST_PASS.with(|c| c.get()) {
        return forced;
    }
    if unique_count == 0 {
        return false;
    }
    let all_short = prepared.iter().all(|pt| pt.raw.chars().count() <= SHORT_TERM);
    if !all_short {
        return true;
    }
    let step = (unique_count / SAMPLE_NAMES).max(1);
    let mut sampled = 0usize;
    let mut passed = 0usize;
    let mut id = 0usize;
    while id < unique_count && sampled < SAMPLE_NAMES {
        let nid = id as u32;
        let n_mask = store.unique_name_mask(nid);
        let p_mask = store.unique_name_pinyin_mask(nid);
        let may_match = prepared.iter().all(|pt| {
            (n_mask & pt.mask) == pt.mask || (pt.can_pinyin && (p_mask & pt.mask) == pt.mask)
        });
        sampled += 1;
        if may_match {
            passed += 1;
        }
        id += step;
    }
    passed * BROAD_OF < sampled * BROAD_SHARE
}

/// 排序字段。数值编码跨 NAPI 边界，比字符串省心。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SortField {
    Name = 0,
    Mtime = 1,
    Size = 2,
    Relevance = 3,
}

impl SortField {
    pub fn from_u32(v: u32) -> Self {
        match v {
            1 => SortField::Mtime,
            2 => SortField::Size,
            3 => SortField::Relevance,
            _ => SortField::Name,
        }
    }
}

/// 排序规格。
#[derive(Clone, Copy, Debug)]
pub struct SortSpec {
    pub field: SortField,
    pub asc: bool,
}

impl SortSpec {
    pub fn new(field: SortField, asc: bool) -> Self {
        Self { field, asc }
    }

    #[cfg(test)]
    pub fn by_name_asc() -> Self {
        Self::new(SortField::Name, true)
    }
}

/// 一次查询的结果：命中列表 + 未被 limit 截断的总数。
pub struct QueryResult {
    pub hits: Vec<SearchHit>,
    pub total_matched: usize,
    pub matched_ids: Option<Vec<u32>>,
    pub cancelled: bool,
}

/// 轻量排序键：把 `SortField` 拆成专用类型，去掉原来的 `i128` + `Option<&str>` 冗余，
/// 且 tie-breaker 直接用 `store.compare_path(a, b)` 零分配比较路径。
///
/// 数值键（`mtime`/`size`）在排序前固化为纯值，彻底隔离后台无锁 `MetaCell::store` 并发写入，
/// 保证全序不被破坏。
struct HeapEntry<'a, K: Copy + Ord> {
    key: K,
    idx: usize,
    asc: bool,
    store: &'a IndexStore,
}

impl<K: Copy + Ord> Ord for HeapEntry<'_, K> {
    #[inline]
    fn cmp(&self, other: &Self) -> Ordering {
        let primary = self.key.cmp(&other.key);
        let ordered = if self.asc { primary } else { primary.reverse() };
        ordered.then_with(|| self.store.compare_path(self.idx, other.idx))
    }
}

impl<K: Copy + Ord> PartialOrd for HeapEntry<'_, K> {
    #[inline]
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl<K: Copy + Ord> PartialEq for HeapEntry<'_, K> {
    #[inline]
    fn eq(&self, other: &Self) -> bool {
        self.cmp(other) == Ordering::Equal
    }
}

impl<K: Copy + Ord> Eq for HeapEntry<'_, K> {}

/// 按名称排序时的专用堆条目（只存 `idx` + `asc`，不拷贝字符串）。
struct NameHeapEntry<'a> {
    idx: usize,
    asc: bool,
    store: &'a IndexStore,
}

impl Ord for NameHeapEntry<'_> {
    #[inline]
    fn cmp(&self, other: &Self) -> Ordering {
        let primary = self
            .store
            .name_lower(self.idx)
            .cmp(self.store.name_lower(other.idx));
        let ordered = if self.asc { primary } else { primary.reverse() };
        ordered.then_with(|| self.store.compare_path(self.idx, other.idx))
    }
}

impl PartialOrd for NameHeapEntry<'_> {
    #[inline]
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl PartialEq for NameHeapEntry<'_> {
    #[inline]
    fn eq(&self, other: &Self) -> bool {
        self.cmp(other) == Ordering::Equal
    }
}

impl Eq for NameHeapEntry<'_> {}

/// 按相关度排序的专用堆条目：全序保证「最好」排在最前（即在 `BinaryHeap` 最大堆中最小）。
struct RelevanceHeapEntry<'a> {
    class: MatchClass,
    score: i32,
    path_len: usize,
    idx: usize,
    store: &'a IndexStore,
}

impl Ord for RelevanceHeapEntry<'_> {
    #[inline]
    fn cmp(&self, other: &Self) -> Ordering {
        other
            .class
            .cmp(&self.class)
            .then_with(|| other.score.cmp(&self.score))
            .then_with(|| self.path_len.cmp(&other.path_len))
            .then_with(|| self.store.compare_path(self.idx, other.idx))
    }
}

impl PartialOrd for RelevanceHeapEntry<'_> {
    #[inline]
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl PartialEq for RelevanceHeapEntry<'_> {
    #[inline]
    fn eq(&self, other: &Self) -> bool {
        self.cmp(other) == Ordering::Equal
    }
}

impl Eq for RelevanceHeapEntry<'_> {}

/// 流式有界 Top-K 选择器：边扫边维护至多 `limit` 个最优元素，
/// **完全不需要先收集一个几十万长的 `matched: Vec<usize>`**！
///
/// 使用 `BinaryHeap::peek_mut()` 原地替换堆顶，每次淘汰只做 1 次 `sift_down`
/// （旧版 `pop` + `push` 要做两次堆调整）。
enum TopK<'a> {
    Name(BinaryHeap<NameHeapEntry<'a>>),
    Mtime(BinaryHeap<HeapEntry<'a, i64>>),
    Size(BinaryHeap<HeapEntry<'a, u64>>),
    Relevance(BinaryHeap<RelevanceHeapEntry<'a>>),
}

impl<'a> TopK<'a> {
    fn new(spec: SortSpec, limit: usize, max_entries: usize) -> Self {
        let cap = limit.min(max_entries).saturating_add(1);
        match spec.field {
            SortField::Name => TopK::Name(BinaryHeap::with_capacity(cap)),
            SortField::Mtime => TopK::Mtime(BinaryHeap::with_capacity(cap)),
            SortField::Size => TopK::Size(BinaryHeap::with_capacity(cap)),
            SortField::Relevance => TopK::Relevance(BinaryHeap::with_capacity(cap)),
        }
    }

    #[inline]
    fn push(&mut self, store: &'a IndexStore, idx: usize, limit: usize, asc: bool) {
        self.push_ranked(store, idx, limit, asc, MatchClass::Contains, 0, 0);
    }

    #[inline]
    fn push_ranked(
        &mut self,
        store: &'a IndexStore,
        idx: usize,
        limit: usize,
        asc: bool,
        class: MatchClass,
        score: i32,
        path_len: usize,
    ) {
        if limit == 0 {
            return;
        }
        match self {
            TopK::Name(heap) => {
                let item = NameHeapEntry { idx, asc, store };
                if heap.len() < limit {
                    heap.push(item);
                } else if let Some(mut top) = heap.peek_mut() {
                    if item < *top {
                        *top = item;
                    }
                }
            }
            TopK::Mtime(heap) => {
                let (_, mtime) = store.metas.load(idx);
                let item = HeapEntry {
                    key: mtime,
                    idx,
                    asc,
                    store,
                };
                if heap.len() < limit {
                    heap.push(item);
                } else if let Some(mut top) = heap.peek_mut() {
                    if item < *top {
                        *top = item;
                    }
                }
            }
            TopK::Size(heap) => {
                let (size, _) = store.metas.load(idx);
                let item = HeapEntry {
                    key: size,
                    idx,
                    asc,
                    store,
                };
                if heap.len() < limit {
                    heap.push(item);
                } else if let Some(mut top) = heap.peek_mut() {
                    if item < *top {
                        *top = item;
                    }
                }
            }
            TopK::Relevance(heap) => {
                let item = RelevanceHeapEntry {
                    class,
                    score,
                    path_len,
                    idx,
                    store,
                };
                if heap.len() < limit {
                    heap.push(item);
                } else if let Some(mut top) = heap.peek_mut() {
                    if item < *top {
                        *top = item;
                    }
                }
            }
        }
    }

    fn into_sorted_scored(self) -> Vec<(usize, MatchClass, i32)> {
        match self {
            TopK::Name(heap) => heap
                .into_sorted_vec()
                .into_iter()
                .map(|e| (e.idx, MatchClass::Contains, 0))
                .collect(),
            TopK::Mtime(heap) => heap
                .into_sorted_vec()
                .into_iter()
                .map(|e| (e.idx, MatchClass::Contains, 0))
                .collect(),
            TopK::Size(heap) => heap
                .into_sorted_vec()
                .into_iter()
                .map(|e| (e.idx, MatchClass::Contains, 0))
                .collect(),
            TopK::Relevance(heap) => heap
                .into_sorted_vec()
                .into_iter()
                .map(|e| (e.idx, e.class, e.score))
                .collect(),
        }
    }
}

/// 合并重叠或相邻的高亮区间。
fn merge_ranges(mut ranges: Vec<MatchRange>) -> Vec<MatchRange> {
    if ranges.len() < 2 {
        return ranges;
    }
    ranges.sort_by_key(|r| (r.start, r.end));
    let mut merged: Vec<MatchRange> = Vec::with_capacity(ranges.len());
    for range in ranges {
        match merged.last_mut() {
            Some(last) if range.start <= last.end => {
                if range.end > last.end {
                    last.end = range.end;
                }
            }
            _ => merged.push(range),
        }
    }
    merged
}

/// 类型 + 后缀 + 目录/文件 + 大小/修改时间过滤。
#[inline]
fn pass_entry_filters(
    store: &IndexStore,
    idx: usize,
    gen: u64,
    type_mask: u32,
    exts: &[String],
    item_kind: Option<ItemKindFilter>,
    size_range: Option<(u64, u64)>,
    mtime_range: Option<(i64, i64)>,
    dir_matches: Option<&[bool]>,
) -> bool {
    let kind = store.kind(idx);
    if type_mask != KIND_ALL && (kind & type_mask) == 0 {
        return false;
    }
    match item_kind {
        Some(ItemKindFilter::Folder) if (kind & KIND_FOLDER) == 0 => return false,
        Some(ItemKindFilter::File) if (kind & KIND_FOLDER) != 0 => return false,
        _ => {}
    }
    if let Some(allowed_dirs) = dir_matches {
        let pid = store.entries[idx].parent_id as usize;
        if !allowed_dirs.get(pid).copied().unwrap_or(false) {
            return false;
        }
    }
    if !exts.is_empty() {
        if (kind & KIND_FOLDER) != 0 {
            return false;
        }
        let lower = store.name_lower(idx);
        let bytes = lower.as_bytes();
        let ok = exts.iter().any(|ext| {
            let n = ext.len();
            if n == 0 || bytes.len() <= n {
                return false;
            }
            bytes[bytes.len() - n - 1] == b'.' && lower.ends_with(ext.as_str())
        });
        if !ok {
            return false;
        }
    }
    if size_range.is_some() || mtime_range.is_some() {
        let (size, mtime) = store.metas.load(idx);
        // 阶段二尚未校准且无有效快照值时，跳过区间误判，避免 0B/0s 污染结果。
        if !store.metas.is_verified(idx, gen) && size == 0 && mtime == 0 {
            return false;
        }
        if let Some((min_s, max_s)) = size_range {
            if (kind & KIND_FOLDER) != 0 || size < min_s || size > max_s {
                return false;
            }
        }
        if let Some((start_t, end_t)) = mtime_range {
            if mtime < start_t || mtime >= end_t {
                return false;
            }
        }
    }
    true
}

enum TokenMatcher<'a> {
    Byte(u8),
    Substr(Box<memmem::Finder<'a>>),
}

impl<'a> TokenMatcher<'a> {
    fn new(needle: &'a [u8]) -> Self {
        if needle.len() == 1 {
            TokenMatcher::Byte(needle[0])
        } else {
            TokenMatcher::Substr(Box::new(memmem::Finder::new(needle)))
        }
    }

    #[inline]
    fn matches(&self, haystack: &[u8]) -> bool {
        match self {
            TokenMatcher::Byte(b) => memchr(*b, haystack).is_some(),
            TokenMatcher::Substr(f) => f.find(haystack).is_some(),
        }
    }
}

#[derive(Clone, Copy)]
struct NameMatchMeta {
    matched: bool,
    class: MatchClass,
    base_score: i32,
}

impl Default for NameMatchMeta {
    fn default() -> Self {
        Self {
            matched: false,
            class: MatchClass::Contains,
            base_score: 0,
        }
    }
}

struct PreparedToken<'a> {
    raw: &'a str,
    mask: u32,
    can_pinyin: bool,
    matcher: TokenMatcher<'a>,
}

/// 在紧凑 `IndexStore` 上执行查询（无 Frecency 上下文的兼容入口）。
#[cfg(test)]
pub fn search(
    store: &IndexStore,
    gen: u64,
    query: &str,
    type_mask: u32,
    limit: usize,
    spec: SortSpec,
    exts: &[String],
) -> QueryResult {
    search_with_rank(
        store,
        gen,
        query,
        type_mask,
        limit,
        spec,
        exts,
        &RankContext::empty(),
    )
}

/// 在紧凑 `IndexStore` 上执行查询，支持：
/// - 唯一名去重池 + 32-bit `char_mask` 预过滤 + 中文拼音（全拼/首字母/多音字）；
/// - 智能相关度排序（`MatchClass` + 路径深度权重 + `Frecency`）；
/// - 零 `matched: Vec<usize>` 扩容的流式有界 Top-K 堆；
/// - 仅对最终入选的 ≤ `limit` 条拼装完整路径与 UTF-16 高亮区间。
pub struct SearchOptions<'a> {
    pub query: &'a str,
    pub type_mask: u32,
    pub limit: usize,
    pub spec: SortSpec,
    pub exts: &'a [String],
    pub mode: SearchMode,
    pub now_sec: i64,
    pub utc_offset_sec: i64,
    pub rank_ctx: &'a RankContext,
    pub within: Option<&'a [u32]>,
    pub collect_matched: bool,
    pub cancel: Option<&'a (dyn Fn() -> bool + Sync)>,
    pub overlay: Option<&'a Overlay>,
}

#[cfg(test)]
#[allow(clippy::too_many_arguments)]
pub fn search_with_rank(
    store: &IndexStore,
    gen: u64,
    query: &str,
    type_mask: u32,
    limit: usize,
    spec: SortSpec,
    exts: &[String],
    rank_ctx: &RankContext,
) -> QueryResult {
    let now_sec = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_secs() as i64);
    search_with_options(
        store,
        gen,
        &SearchOptions {
            query,
            type_mask,
            limit,
            spec,
            exts,
            mode: SearchMode::Primary,
            now_sec,
            utc_offset_sec: 0,
            rank_ctx,
            within: None,
            collect_matched: false,
            cancel: None,
            overlay: None,
        },
    )
}

pub fn search_with_options(
    store: &IndexStore,
    gen: u64,
    opts: &SearchOptions<'_>,
) -> QueryResult {
    let empty_cancelled = QueryResult {
        hits: Vec::new(),
        total_matched: 0,
        matched_ids: None,
        cancelled: true,
    };
    let is_cancelled = || opts.cancel.is_some_and(|f| f());

    let parsed: ParsedQuery = parse_query(opts.query, opts.now_sec, opts.utc_offset_sec);

    // 矛盾/空区间过滤（反向 size:、file:+folder:、无公共前缀的重复 in: 等）：
    // 解析阶段已标记 impossible，这里直接零命中，绝不忽略矛盾条件放宽结果。
    if parsed.impossible {
        return QueryResult {
            hits: Vec::new(),
            total_matched: 0,
            matched_ids: None,
            cancelled: false,
        };
    }

    // SimilarOnly 模式下：无文件名词或 `'exact` 严格字面模式直接返回空。
    if opts.mode == SearchMode::SimilarOnly
        && (parsed.strict_literal || parsed.name_tokens.is_empty())
    {
        return QueryResult {
            hits: Vec::new(),
            total_matched: 0,
            matched_ids: None,
            cancelled: false,
        };
    }

    // 保留原始词序供 `classify_primary` 与 `fuzzy` 判定 Exact / Prefix；
    // 另建长度降序副本供 `prepared` 匹配器最快短路。
    let orig_tokens = &parsed.name_tokens;
    let mut tokens = parsed.name_tokens.clone();
    tokens.sort_by_key(|a| std::cmp::Reverse(a.len()));

    // SimilarOnly 永远按 (Fuzzy, score) 相关度排序，与主列表请求的 Name/Mtime/Size 排序
    // 及方向解耦：Top-K 选择与 Overlay 合并必须使用同一个排序键，否则 sort != Relevance
    // 时主索引按请求字段选择/方向、Overlay 却按 class/score 合并，顺序会混乱且 Overlay
    // 被错误降级到 Contains/0 之后。
    //
    // 主通道下，空文件名词（或纯条件过滤）时相关度排序自动回退到「最近修改优先」。
    let effective_spec = if opts.mode == SearchMode::SimilarOnly {
        SortSpec::new(SortField::Relevance, false)
    } else if opts.spec.field == SortField::Relevance && tokens.is_empty() {
        SortSpec::new(SortField::Mtime, false)
    } else {
        opts.spec
    };

    // 合并 UI 分类掩码与语法 `type:` 掩码。
    let effective_type_mask = if parsed.type_mask == 0 {
        opts.type_mask
    } else if opts.type_mask == KIND_ALL {
        parsed.type_mask
    } else {
        opts.type_mask & parsed.type_mask
    };

    // 归一化外部传入后缀并与语法 `ext:` 合并。
    let normalized_ui_exts: Vec<String> = opts
        .exts
        .iter()
        .map(|e| {
            e.trim()
                .to_ascii_lowercase()
                .trim_start_matches(['*', '.'])
                .trim_end_matches('.')
                .to_string()
        })
        .filter(|e| !e.is_empty())
        .collect();

    let both_exts_non_empty = !normalized_ui_exts.is_empty() && !parsed.exts.is_empty();
    let effective_exts: Vec<String> = if normalized_ui_exts.is_empty() {
        parsed.exts.clone()
    } else if parsed.exts.is_empty() {
        normalized_ui_exts
    } else {
        normalized_ui_exts
            .into_iter()
            .filter(|e| parsed.exts.contains(e))
            .collect()
    };

    // UI 后缀与语法 `ext:` 均非空但交集为空，或 UI 显式传入空后缀时，直接返回空结果。
    let has_empty_ui_ext = opts.exts.iter().any(|e| e.trim().is_empty());
    if (both_exts_non_empty && effective_exts.is_empty())
        || (has_empty_ui_ext && effective_exts.is_empty() && parsed.exts.is_empty())
    {
        return QueryResult {
            hits: Vec::new(),
            total_matched: 0,
            matched_ids: None,
            cancelled: false,
        };
    }

    let dir_matches_vec: Option<Vec<bool>> =
        if parsed.dir_tokens.is_empty() && parsed.dir_prefix.is_none() {
            None
        } else {
            let dir_finders: Vec<memmem::Finder<'_>> = parsed
                .dir_tokens
                .iter()
                .map(|d| memmem::Finder::new(d.as_bytes()))
                .collect();
            let prefix = parsed.dir_prefix.as_deref();
            Some(
                (0..store.dir_count())
                    .map(|d| {
                        let dp = store.dir_path(d as u32);
                        let prefix_ok = prefix.map_or(true, |p| dir_under_prefix(dp, p));
                        prefix_ok
                            && (dir_finders.is_empty() || dir_tokens_match(dp, &dir_finders))
                    })
                    .collect(),
            )
        };
    let dir_matches = dir_matches_vec.as_deref();

    let active_overlay = opts.overlay.filter(|ov| !ov.is_empty());
    let n = opts.within.map_or(store.len(), <[u32]>::len);
    let limit = opts.limit.min(store.len());
    let mut total_matched = 0usize;
    let mut top = TopK::new(effective_spec, limit, store.len());
    // Overlay 活跃时复用同一路径缓冲：避免为每个候选命中分配完整 `String`。
    let mut path_scratch = String::new();

    if tokens.is_empty() {
        let mut chunk_start = 0usize;
        while chunk_start < n {
            if is_cancelled() {
                return empty_cancelled;
            }
            let chunk_end = (chunk_start + CHUNK_SIZE).min(n);
            for pos in chunk_start..chunk_end {
                let idx = opts.within.map_or(pos, |w| w[pos] as usize);
                if !pass_entry_filters(
                    store,
                    idx,
                    gen,
                    effective_type_mask,
                    &effective_exts,
                    parsed.item_kind,
                    parsed.size_range,
                    parsed.mtime_range,
                    dir_matches,
                ) {
                    continue;
                }
                if let Some(ov) = active_overlay {
                    if overlay_overrides_entry(ov, store, idx) {
                        continue;
                    }
                }
                total_matched += 1;
                top.push(store, idx, limit, effective_spec.asc);
            }
            chunk_start = chunk_end;
        }
        let chosen = top.into_sorted_scored();
        let mut scored_hits: Vec<(MatchClass, i32, SearchHit)> = chosen
            .into_iter()
            .map(|(idx, class, score)| (class, score, build_hit(store, idx, gen, Vec::new())))
            .collect();
        if let Some(ov) = active_overlay {
            merge_overlay_hits(
                &mut scored_hits,
                &mut total_matched,
                ov,
                &parsed,
                effective_type_mask,
                &effective_exts,
                orig_tokens,
                opts.mode,
                effective_spec,
                opts.limit,
                opts.rank_ctx,
            );
        }
        let hits = scored_hits.into_iter().map(|(_, _, h)| h).collect();
        return QueryResult {
            hits,
            total_matched,
            matched_ids: None,
            cancelled: false,
        };
    }

    let prepared: Vec<PreparedToken<'_>> = tokens
        .iter()
        .map(|t| PreparedToken {
            raw: t.as_str(),
            mask: char_mask(t),
            can_pinyin: !parsed.strict_literal && t.bytes().all(|b| b.is_ascii_lowercase()),
            matcher: TokenMatcher::new(t.as_bytes()),
        })
        .collect();

    // 阶段一：在去重后的唯一名池上完成匹配。
    // 当 `within` 候选集远小于唯一名池时，仅惰性求值 `within` 实际引用的 `name_id`，避免全池扫描。
    let unique_count = store.unique_name_count();
    let eval_name = |name_id: u32| -> NameMatchMeta {
        let n_mask = store.unique_name_mask(name_id);
        let p_mask = store.unique_name_pinyin_mask(name_id);
        let name_lower = store.unique_name_lower(name_id);
        let hay = name_lower.as_bytes();

        let mut primary_matched = true;
        let mut all_literal = true;
        let mut any_pinyin_prefix = false;

        for pt in &prepared {
            let literal_possible = (n_mask & pt.mask) == pt.mask;
            if literal_possible && pt.matcher.matches(hay) {
                continue;
            }
            if pt.can_pinyin && (p_mask & pt.mask) == pt.mask {
                if let Some(is_prefix) =
                    match_token_in_spellings(store.unique_name_spellings(name_id), pt.raw)
                {
                    all_literal = false;
                    if is_prefix {
                        any_pinyin_prefix = true;
                    }
                    continue;
                }
            }
            primary_matched = false;
            break;
        }

        if opts.mode == SearchMode::Primary {
            if primary_matched {
                let (class, base_score) = if effective_spec.field == SortField::Relevance {
                    classify_primary(name_lower, orig_tokens, all_literal, any_pinyin_prefix)
                } else {
                    (MatchClass::Contains, 0)
                };
                return NameMatchMeta {
                    matched: true,
                    class,
                    base_score,
                };
            }
            NameMatchMeta::default()
        } else {
            if primary_matched {
                return NameMatchMeta::default();
            }
            let mask_ok = prepared.iter().all(|pt| (n_mask & pt.mask) == pt.mask);
            if !mask_ok {
                return NameMatchMeta::default();
            }
            // 这里只判断“小写名是否包含全部 token 的子序列”；真实分数在阶段二用
            // 原始文件名逐条重算（保留驼峰加分，使主索引与 Overlay 同文件同分同序），
            // 且使用仅打分路径，不为每个候选构造即将丢弃的 UTF-16 高亮区间。
            if fuzzy_score_only(name_lower, name_lower, orig_tokens).is_some() {
                NameMatchMeta {
                    matched: true,
                    class: MatchClass::Fuzzy,
                    base_score: 0,
                }
            } else {
                NameMatchMeta::default()
            }
        }
    };

    enum NameMatchTable {
        Dense(Vec<NameMatchMeta>),
        Sparse(FxHashMap<u32, NameMatchMeta>),
        /// 高频短词跳过唯一名第一遍：零中间表分配，在阶段二按需直接评估。
        Direct,
    }
    impl NameMatchTable {
        #[inline]
        fn get(&self, name_id: u32, eval: &impl Fn(u32) -> NameMatchMeta) -> NameMatchMeta {
            match self {
                NameMatchTable::Dense(v) => v[name_id as usize],
                NameMatchTable::Sparse(m) => m.get(&name_id).copied().unwrap_or_default(),
                NameMatchTable::Direct => eval(name_id),
            }
        }
    }

    let name_matches = if let Some(within) = opts.within.filter(|w| w.len() * 4 < unique_count) {
        let mut map: FxHashMap<u32, NameMatchMeta> = FxHashMap::default();
        map.reserve(within.len().min(4096));
        let mut chunk_start = 0usize;
        while chunk_start < within.len() {
            if is_cancelled() {
                return empty_cancelled;
            }
            let chunk_end = (chunk_start + CHUNK_SIZE).min(within.len());
            for &doc_id in &within[chunk_start..chunk_end] {
                let nid = store.entries[doc_id as usize].name_id;
                map.entry(nid).or_insert_with(|| eval_name(nid));
            }
            chunk_start = chunk_end;
        }
        NameMatchTable::Sparse(map)
    } else if !first_pass_pays(store, &prepared, unique_count) {
        NameMatchTable::Direct
    } else if unique_count >= 64_000 {
        // 百万级索引（>= 64K 唯一名）：按分块并行评估唯一名，每块边界检查取消标志。
        let mut vec_matches = vec![NameMatchMeta::default(); unique_count];
        let threads = std::thread::available_parallelism()
            .map(|n| (n.get() / 2).clamp(2, 4))
            .unwrap_or(2);
        let block = (unique_count + threads - 1) / threads;
        let cancelled = std::sync::atomic::AtomicBool::new(false);
        std::thread::scope(|s| {
            for (t_idx, slice) in vec_matches.chunks_mut(block).enumerate() {
                let base = t_idx * block;
                let eval_ref = &eval_name;
                let cancel_ref = &is_cancelled;
                let flag_ref = &cancelled;
                s.spawn(move || {
                    let mut off = 0usize;
                    while off < slice.len() {
                        if flag_ref.load(std::sync::atomic::Ordering::Relaxed) || cancel_ref() {
                            flag_ref.store(true, std::sync::atomic::Ordering::Relaxed);
                            return;
                        }
                        let end = (off + CHUNK_SIZE).min(slice.len());
                        for i in off..end {
                            slice[i] = eval_ref((base + i) as u32);
                        }
                        off = end;
                    }
                });
            }
        });
        if cancelled.load(std::sync::atomic::Ordering::Relaxed) {
            return empty_cancelled;
        }
        NameMatchTable::Dense(vec_matches)
    } else {
        let mut vec_matches = vec![NameMatchMeta::default(); unique_count];
        let mut u_start = 0usize;
        while u_start < unique_count {
            if is_cancelled() {
                return empty_cancelled;
            }
            let u_end = (u_start + CHUNK_SIZE).min(unique_count);
            for name_id in u_start..u_end {
                vec_matches[name_id] = eval_name(name_id as u32);
            }
            u_start = u_end;
        }
        NameMatchTable::Dense(vec_matches)
    };

    let mut collected_ids: Option<Vec<u32>> = opts.collect_matched.then(Vec::new);

    // 阶段二：按 16K 分块扫描条目（或 within 子集），每块边界检查取消标志。
    let rank_ctx = opts.rank_ctx;
    if effective_spec.field == SortField::Relevance || opts.mode == SearchMode::SimilarOnly {
        let dir_count = store.dir_count();
        let dir_bonuses: Vec<i32> = (0..dir_count)
            .map(|d| path_bonus(store.dir_path(d as u32)))
            .collect();
        let dir_lens: Vec<usize> = (0..dir_count)
            .map(|d| {
                let dp = store.dir_path(d as u32);
                dp.len() + usize::from(!dp.is_empty() && !dp.ends_with('/') && !dp.ends_with('\\'))
            })
            .collect();

        let frecency_dirs: FxHashSet<&str> = rank_ctx
            .frecency
            .keys()
            .filter_map(|p| {
                let (d, _) = crate::model::split_parent_name(p);
                (!d.is_empty()).then_some(d)
            })
            .collect();
        let dir_has_frecency: Vec<bool> = if frecency_dirs.is_empty() {
            Vec::new()
        } else {
            (0..dir_count)
                .map(|d| frecency_dirs.contains(store.dir_path(d as u32)))
                .collect()
        };

        let mut chunk_start = 0usize;
        while chunk_start < n {
            if is_cancelled() {
                return empty_cancelled;
            }
            let chunk_end = (chunk_start + CHUNK_SIZE).min(n);
            for pos in chunk_start..chunk_end {
                let idx = opts.within.map_or(pos, |w| w[pos] as usize);
                if !pass_entry_filters(
                    store,
                    idx,
                    gen,
                    effective_type_mask,
                    &effective_exts,
                    parsed.item_kind,
                    parsed.size_range,
                    parsed.mtime_range,
                    dir_matches,
                ) {
                    continue;
                }
                let entry = &store.entries[idx];
                let nm = name_matches.get(entry.name_id, &eval_name);
                if !nm.matched {
                    continue;
                }
                if let Some(ov) = active_overlay {
                    if overlay_overrides_entry(ov, store, idx) {
                        continue;
                    }
                }
                let pid = entry.parent_id as usize;
                // SimilarOnly：按原始文件名仅打分（无 UTF-16 span 分配）。与 Overlay 的
                // `match_overlay_name` 使用同一 `fuzzy_*` 评分核心，保证驼峰等加分一致。
                let (class, base_score) = if opts.mode == SearchMode::SimilarOnly {
                    let lower = store.name_lower(idx);
                    let orig = store.name(idx);
                    let Some(fuzzy_score) = fuzzy_score_only(orig, lower, orig_tokens) else {
                        continue;
                    };
                    (MatchClass::Fuzzy, fuzzy_score)
                } else {
                    (nm.class, nm.base_score)
                };
                total_matched += 1;
                if let Some(ids) = collected_ids.as_mut() {
                    if ids.len() < MAX_NARROW_IDS {
                        ids.push(idx as u32);
                    }
                }
                let freq = if !dir_has_frecency.is_empty() && dir_has_frecency[pid] {
                    build_path_into(store, idx, &mut path_scratch);
                    rank_ctx.frecency_bonus_for(&path_scratch)
                } else {
                    0
                };
                let score = base_score + dir_bonuses[pid] + freq;
                let path_len = dir_lens[pid] + entry.name_len as usize;
                top.push_ranked(store, idx, limit, false, class, score, path_len);
            }
            chunk_start = chunk_end;
        }
    } else {
        let mut chunk_start = 0usize;
        while chunk_start < n {
            if is_cancelled() {
                return empty_cancelled;
            }
            let chunk_end = (chunk_start + CHUNK_SIZE).min(n);
            for pos in chunk_start..chunk_end {
                let idx = opts.within.map_or(pos, |w| w[pos] as usize);
                if !pass_entry_filters(
                    store,
                    idx,
                    gen,
                    effective_type_mask,
                    &effective_exts,
                    parsed.item_kind,
                    parsed.size_range,
                    parsed.mtime_range,
                    dir_matches,
                ) {
                    continue;
                }
                let name_id = store.entries[idx].name_id;
                if !name_matches.get(name_id, &eval_name).matched {
                    continue;
                }
                if let Some(ov) = active_overlay {
                    if overlay_overrides_entry(ov, store, idx) {
                        continue;
                    }
                }
                total_matched += 1;
                if let Some(ids) = collected_ids.as_mut() {
                    if ids.len() < MAX_NARROW_IDS {
                        ids.push(idx as u32);
                    }
                }
                top.push(store, idx, limit, effective_spec.asc);
            }
            chunk_start = chunk_end;
        }
    }

    if let Some(ids) = collected_ids.as_ref() {
        if ids.len() >= MAX_NARROW_IDS {
            collected_ids = None;
        }
    }

    let chosen = top.into_sorted_scored();
    let finders: Vec<(&str, memmem::Finder<'_>)> = tokens
        .iter()
        .map(|t| (t.as_str(), memmem::Finder::new(t.as_bytes())))
        .collect();

    let mut scored_hits: Vec<(MatchClass, i32, SearchHit)> = chosen
        .into_iter()
        .map(|(idx, class, score)| {
            let lower = store.name_lower(idx);
            let orig = store.name(idx);
            if opts.mode == SearchMode::SimilarOnly {
                let ranges = fuzzy_utf16_ranges(orig, lower, orig_tokens)
                    .map(|(_, r)| merge_ranges(r))
                    .unwrap_or_default();
                return (class, score, build_hit(store, idx, gen, ranges));
            }
            let ranges = compute_primary_ranges(orig, lower, &finders, parsed.strict_literal);
            (class, score, build_hit(store, idx, gen, ranges))
        })
        .collect();

    if let Some(ov) = active_overlay {
        merge_overlay_hits(
            &mut scored_hits,
            &mut total_matched,
            ov,
            &parsed,
            effective_type_mask,
            &effective_exts,
            orig_tokens,
            opts.mode,
            effective_spec,
            opts.limit,
            opts.rank_ctx,
        );
    }

    let hits = scored_hits.into_iter().map(|(_, _, h)| h).collect();
    QueryResult {
        hits,
        total_matched,
        matched_ids: collected_ids,
        cancelled: false,
    }
}

fn compute_primary_ranges(
    orig: &str,
    lower: &str,
    finders: &[(&str, memmem::Finder<'_>)],
    strict_literal: bool,
) -> Vec<MatchRange> {
    let haystack = lower.as_bytes();
    let mut ranges: Vec<MatchRange> = Vec::with_capacity(finders.len());
    for (token, finder) in finders {
        let nlen = finder.needle().len();
        let mut found_literal = false;
        for pos in finder.find_iter(haystack) {
            found_literal = true;
            let (start, end) = byte_span_to_utf16(orig, pos, pos + nlen);
            ranges.push(MatchRange { start, end });
        }
        if !found_literal && !strict_literal && token.bytes().all(|b| b.is_ascii_lowercase()) {
            for (sb, eb) in pinyin_match_byte_spans(orig, token) {
                let (start, end) = byte_span_to_utf16(orig, sb, eb);
                ranges.push(MatchRange { start, end });
            }
        }
    }
    merge_ranges(ranges)
}

#[allow(clippy::too_many_arguments)]
fn merge_overlay_hits(
    scored_hits: &mut Vec<(MatchClass, i32, SearchHit)>,
    total_matched: &mut usize,
    overlay: &Overlay,
    parsed: &ParsedQuery,
    type_mask: u32,
    exts: &[String],
    tokens: &[String],
    mode: SearchMode,
    spec: SortSpec,
    limit: usize,
    rank_ctx: &RankContext,
) {
    let dir_finders: Vec<memmem::Finder<'_>> = parsed
        .dir_tokens
        .iter()
        .map(|d| memmem::Finder::new(d.as_bytes()))
        .collect();
    let finders: Vec<(&str, memmem::Finder<'_>)> = tokens
        .iter()
        .map(|t| (t.as_str(), memmem::Finder::new(t.as_bytes())))
        .collect();

    let mut extra: Vec<(MatchClass, i32, SearchHit)> = Vec::new();
    for ov_entry in overlay.added_entries() {
        if !pass_overlay_filters(ov_entry, parsed, type_mask, exts, &dir_finders) {
            continue;
        }
        let (matched, class, base_score, ranges) =
            match_overlay_name(ov_entry, tokens, &finders, parsed.strict_literal, mode);
        if !matched {
            continue;
        }
        *total_matched += 1;
        let (dir_p, _) = crate::model::split_parent_name(&ov_entry.path);
        let score = base_score + path_bonus(dir_p) + rank_ctx.frecency_bonus_for(&ov_entry.path);
        extra.push((
            class,
            score,
            SearchHit {
                name: ov_entry.name.clone(),
                path: ov_entry.path.clone(),
                kind: ov_entry.kind,
                size: ov_entry.size,
                mtime: ov_entry.mtime,
                verified: true,
                failed: false,
                ranges,
            },
        ));
    }

    if extra.is_empty() {
        return;
    }

    scored_hits.extend(extra);
    if spec.field == SortField::Relevance || mode == SearchMode::SimilarOnly {
        scored_hits.sort_by(|a, b| {
            b.0.cmp(&a.0)
                .then_with(|| b.1.cmp(&a.1))
                .then_with(|| a.2.path.len().cmp(&b.2.path.len()))
                .then_with(|| a.2.path.cmp(&b.2.path))
        });
    } else {
        scored_hits.sort_by(|a, b| {
            let ord = match spec.field {
                SortField::Mtime => a.2.mtime.cmp(&b.2.mtime),
                SortField::Size => a.2.size.cmp(&b.2.size),
                _ => a
                    .2
                    .name
                    .to_ascii_lowercase()
                    .cmp(&b.2.name.to_ascii_lowercase()),
            };
            let ordered = if spec.asc { ord } else { ord.reverse() };
            ordered.then_with(|| a.2.path.cmp(&b.2.path))
        });
    }
    scored_hits.truncate(limit);
}

#[inline]
fn dir_under_prefix(dir_path: &str, prefix: &str) -> bool {
    path_is_under_prefix(dir_path, prefix)
}

/// 把 `store[idx]` 的完整路径写入复用缓冲（无每命中堆分配）。
#[inline]
fn build_path_into(store: &IndexStore, idx: usize, out: &mut String) {
    out.clear();
    let Some(e) = store.entries.get(idx) else {
        return;
    };
    let dir = store.dir_path(e.parent_id);
    out.push_str(dir);
    if !dir.is_empty() && !dir.ends_with('/') && !dir.ends_with('\\') {
        out.push(if dir.contains('\\') { '\\' } else { '/' });
    }
    out.push_str(store.name(idx));
}

/// 主索引条目是否被 Overlay 覆盖（同路径 added 或 removed / 已删目录前缀下）。
///
/// 直接委托 `Overlay::is_overridden_entry`（P2-40）：`<=512B` 路径栈缓冲拼接、`removed_dirs`
/// 哈希祖先链查找，零堆分配。`overlay::tests::is_overridden_entry_matches_path_api` 保证
/// 其与旧的 `is_overridden(&full_path)` 语义一致。
#[inline]
fn overlay_overrides_entry(ov: &Overlay, store: &IndexStore, idx: usize) -> bool {
    ov.is_overridden_entry(store, idx)
}

fn pass_overlay_filters(
    e: &OverlayEntry,
    parsed: &ParsedQuery,
    type_mask: u32,
    exts: &[String],
    dir_finders: &[memmem::Finder<'_>],
) -> bool {
    if type_mask != KIND_ALL && (e.kind & type_mask) == 0 {
        return false;
    }
    match parsed.item_kind {
        Some(ItemKindFilter::Folder) if (e.kind & KIND_FOLDER) == 0 => return false,
        Some(ItemKindFilter::File) if (e.kind & KIND_FOLDER) != 0 => return false,
        _ => {}
    }
    if !dir_finders.is_empty() || parsed.dir_prefix.is_some() {
        let (dir_p, _) = crate::model::split_parent_name(&e.path);
        if let Some(p) = parsed.dir_prefix.as_deref() {
            if !dir_under_prefix(dir_p, p) {
                return false;
            }
        }
        if !dir_finders.is_empty() && !dir_tokens_match(dir_p, dir_finders) {
            return false;
        }
    }
    if !exts.is_empty() {
        if (e.kind & KIND_FOLDER) != 0 {
            return false;
        }
        let bytes = e.name_lower.as_bytes();
        let ok = exts.iter().any(|ext| {
            let n = ext.len();
            n > 0 && bytes.len() > n && bytes[bytes.len() - n - 1] == b'.' && e.name_lower.ends_with(ext.as_str())
        });
        if !ok {
            return false;
        }
    }
    if let Some((min_s, max_s)) = parsed.size_range {
        if (e.kind & KIND_FOLDER) != 0 || e.size < min_s || e.size > max_s {
            return false;
        }
    }
    if let Some((st, et)) = parsed.mtime_range {
        if e.mtime < st || e.mtime >= et {
            return false;
        }
    }
    true
}

fn match_overlay_name(
    e: &OverlayEntry,
    tokens: &[String],
    finders: &[(&str, memmem::Finder<'_>)],
    strict_literal: bool,
    mode: SearchMode,
) -> (bool, MatchClass, i32, Vec<MatchRange>) {
    if tokens.is_empty() {
        return (true, MatchClass::Contains, 0, Vec::new());
    }
    let hay = e.name_lower.as_bytes();
    let mut all_literal = true;
    let mut any_pinyin_prefix = false;
    let mut primary_matched = true;
    for (tok, finder) in finders {
        if finder.find(hay).is_some() {
            continue;
        }
        if !strict_literal && tok.bytes().all(|b| b.is_ascii_lowercase()) {
            // 与主索引 `match_token_in_spellings` 共用同一套读音组合 + 音节边界规则。
            if let Some(is_pref) = match_token_in_name(&e.name_lower, tok) {
                all_literal = false;
                if is_pref {
                    any_pinyin_prefix = true;
                }
                continue;
            }
        }
        primary_matched = false;
        break;
    }

    if mode == SearchMode::Primary {
        if !primary_matched {
            return (false, MatchClass::Contains, 0, Vec::new());
        }
        let (class, base) = classify_primary(&e.name_lower, tokens, all_literal, any_pinyin_prefix);
        let ranges = compute_primary_ranges(&e.name, &e.name_lower, finders, strict_literal);
        (true, class, base, ranges)
    } else {
        if primary_matched {
            return (false, MatchClass::Fuzzy, 0, Vec::new());
        }
        match fuzzy_utf16_ranges(&e.name, &e.name_lower, tokens) {
            Some((sc, ranges)) => (true, MatchClass::Fuzzy, sc, merge_ranges(ranges)),
            None => (false, MatchClass::Fuzzy, 0, Vec::new()),
        }
    }
}

#[inline]
fn build_hit(store: &IndexStore, idx: usize, gen: u64, ranges: Vec<MatchRange>) -> SearchHit {
    // 读顺序与 MetaCell::store 配对：先 Acquire 读 gen，再读 size/mtime。
    let verified = store.metas.is_verified(idx, gen);
    let failed = store.metas.is_failed(idx, gen);
    let (size, mtime) = store.metas.load(idx);
    SearchHit {
        name: store.name(idx).to_string(),
        path: store.full_path(idx),
        kind: store.kind(idx),
        size,
        mtime,
        verified,
        failed,
        ranges,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::file_kind::{KIND_ALL, KIND_DOCUMENT, KIND_FOLDER, KIND_IMAGE};
    use crate::model::IndexBuilder;

    fn search_default(
        store: &IndexStore,
        query: &str,
        type_mask: u32,
        limit: usize,
        spec: SortSpec,
    ) -> QueryResult {
        super::search(store, 0, query, type_mask, limit, spec, &[])
    }

    fn build_store(items: &[(&str, u32, u64, i64)]) -> IndexStore {
        let mut b = IndexBuilder::with_capacity(items.len());
        for &(p, kind, size, mtime) in items {
            b.push_path(p, kind, size, mtime);
        }
        b.finish()
    }

    fn fixture() -> IndexStore {
        build_store(&[
            (
                "/storage/Users/currentUser/Documents/2025年度总结报告.docx",
                KIND_DOCUMENT,
                10,
                100,
            ),
            (
                "/storage/Users/currentUser/Documents/2026年度鸿蒙架构方案设计.pdf",
                KIND_DOCUMENT,
                30,
                300,
            ),
            (
                "/storage/Users/currentUser/Documents/鸿蒙文件搜索技术方案.pdf",
                KIND_DOCUMENT,
                20,
                200,
            ),
        ])
    }

    fn names(r: &QueryResult) -> Vec<String> {
        r.hits.iter().map(|h| h.name.clone()).collect()
    }

    #[test]
    fn default_name_sort_is_deterministic() {
        let store = fixture();
        let r = search_default(&store, "", KIND_ALL, 10, SortSpec::by_name_asc());
        assert_eq!(r.total_matched, 3);
        let mut expected = names(&r);
        expected.sort_by_key(|s: &String| s.to_ascii_lowercase());
        assert_eq!(names(&r), expected);
    }

    #[test]
    fn sort_by_mtime_desc() {
        let store = fixture();
        let r = search_default(
            &store,
            "",
            KIND_ALL,
            10,
            SortSpec::new(SortField::Mtime, false),
        );
        assert_eq!(
            names(&r),
            vec![
                "2026年度鸿蒙架构方案设计.pdf",
                "鸿蒙文件搜索技术方案.pdf",
                "2025年度总结报告.docx"
            ]
        );
    }

    #[test]
    fn sort_by_size_asc() {
        let store = fixture();
        let r = search_default(
            &store,
            "",
            KIND_ALL,
            10,
            SortSpec::new(SortField::Size, true),
        );
        assert_eq!(
            names(&r),
            vec![
                "2025年度总结报告.docx",
                "鸿蒙文件搜索技术方案.pdf",
                "2026年度鸿蒙架构方案设计.pdf"
            ]
        );
    }

    #[test]
    fn name_ties_are_broken_by_path() {
        let store = build_store(&[
            ("/b/same.txt", KIND_DOCUMENT, 1, 1),
            ("/a/same.txt", KIND_DOCUMENT, 1, 1),
        ]);
        let r = search_default(&store, "", KIND_ALL, 10, SortSpec::by_name_asc());
        let paths: Vec<&str> = r.hits.iter().map(|h| h.path.as_str()).collect();
        assert_eq!(paths, vec!["/a/same.txt", "/b/same.txt"]);
    }

    #[test]
    fn total_matched_ignores_limit() {
        let store = fixture();
        let r = search_default(&store, "", KIND_ALL, 1, SortSpec::by_name_asc());
        assert_eq!(r.hits.len(), 1);
        assert_eq!(r.total_matched, 3);
    }

    #[test]
    fn test_search_ranges_for_report_and_year() {
        let store = fixture();
        for query in ["报告", "2025", "年度", "202"] {
            let r = search_default(&store, query, KIND_ALL, 50, SortSpec::by_name_asc());
            assert!(!r.hits.is_empty(), "query '{}' should match", query);
            for hit in &r.hits {
                for range in &hit.ranges {
                    let units: Vec<u16> = hit
                        .name
                        .encode_utf16()
                        .skip(range.start)
                        .take(range.end - range.start)
                        .collect();
                    let marked = String::from_utf16(&units).unwrap();
                    assert!(
                        query.contains(&marked) || marked.contains(query),
                        "unexpected highlight '{}' for query '{}'",
                        marked,
                        query
                    );
                }
            }
        }
    }

    #[test]
    fn order_is_independent_of_storage_position() {
        let s1 = build_store(&[
            ("/d/a.pdf", KIND_DOCUMENT, 1, 100),
            ("/d/b.pdf", KIND_DOCUMENT, 2, 300),
            ("/d/c.pdf", KIND_DOCUMENT, 3, 200),
        ]);
        let s2 = build_store(&[
            ("/d/c.pdf", KIND_DOCUMENT, 3, 200),
            ("/d/b.pdf", KIND_DOCUMENT, 2, 300),
            ("/d/a.pdf", KIND_DOCUMENT, 1, 100),
        ]);
        let spec = SortSpec::new(SortField::Mtime, false);
        let q1 = names(&search_default(&s1, "pdf", KIND_ALL, 10, spec));
        let q2 = names(&search_default(&s2, "pdf", KIND_ALL, 10, spec));
        assert_eq!(q1, q2);
        assert_eq!(q1, vec!["b.pdf", "c.pdf", "a.pdf"]);
    }

    #[test]
    fn limit_returns_top_n_by_mtime() {
        let mut b = IndexBuilder::with_capacity(1000);
        for i in 0..1000u64 {
            b.push_path(&format!("/d/file{i}.pdf"), KIND_DOCUMENT, i, i as i64);
        }
        let store = b.finish();
        let r = search_default(
            &store,
            "pdf",
            KIND_ALL,
            5,
            SortSpec::new(SortField::Mtime, false),
        );
        assert_eq!(r.hits.len(), 5);
        assert_eq!(r.hits[0].name, "file999.pdf");
        assert_eq!(r.hits[4].name, "file995.pdf");
        assert_eq!(r.total_matched, 1000);
    }

    #[test]
    fn zero_limit_is_empty_but_counts() {
        let store = fixture();
        let r = search_default(&store, "pdf", KIND_ALL, 0, SortSpec::by_name_asc());
        assert!(r.hits.is_empty());
        assert_eq!(r.total_matched, 2);

        let r2 = search_default(&store, "", KIND_ALL, 0, SortSpec::by_name_asc());
        assert!(r2.hits.is_empty());
        assert_eq!(r2.total_matched, 3);
    }

    #[test]
    fn highlights_and_merges_ranges() {
        let store = build_store(&[
            ("/d/ab-ab-ab.pdf", KIND_DOCUMENT, 1, 1),
            ("/d/abc.pdf", KIND_DOCUMENT, 1, 1),
            ("/d/年度报告年度报告.pdf", KIND_DOCUMENT, 1, 1),
        ]);
        let r = search_default(&store, "ab", KIND_ALL, 10, SortSpec::by_name_asc());
        let h = r.hits.iter().find(|x| x.name == "ab-ab-ab.pdf").unwrap();
        assert_eq!(
            h.ranges.iter().map(|x| (x.start, x.end)).collect::<Vec<_>>(),
            vec![(0, 2), (3, 5), (6, 8)]
        );

        let r2 = search_default(&store, "ab bc", KIND_ALL, 10, SortSpec::by_name_asc());
        assert_eq!(
            r2.hits[0]
                .ranges
                .iter()
                .map(|x| (x.start, x.end))
                .collect::<Vec<_>>(),
            vec![(0, 3)]
        );

        let r3 = search_default(&store, "年度", KIND_ALL, 10, SortSpec::by_name_asc());
        assert_eq!(
            r3.hits[0]
                .ranges
                .iter()
                .map(|x| (x.start, x.end))
                .collect::<Vec<_>>(),
            vec![(0, 2), (4, 6)]
        );
    }

    #[test]
    fn filters_by_type_mask_and_exts() {
        let store = build_store(&[
            ("/d/a.pdf", KIND_DOCUMENT, 1, 1),
            ("/d/b.png", KIND_IMAGE, 1, 1),
            ("/d/报告.pdf", KIND_FOLDER, 0, 0),
            ("/d/xpdf", KIND_DOCUMENT, 1, 1),
        ]);
        let r = search_default(&store, "", KIND_DOCUMENT, 10, SortSpec::by_name_asc());
        assert_eq!(r.total_matched, 2);

        let exts = vec!["pdf".to_string()];
        let r2 = super::search(&store, 0, "", KIND_ALL, 10, SortSpec::by_name_asc(), &exts);
        assert_eq!(names(&r2), vec!["a.pdf"]);
        assert_eq!(r2.total_matched, 1);

        let empty_ext = vec!["".to_string()];
        let r3 = super::search(
            &store,
            0,
            "",
            KIND_ALL,
            10,
            SortSpec::by_name_asc(),
            &empty_ext,
        );
        assert!(r3.hits.is_empty());
    }

    #[test]
    fn small_limit_is_prefix_of_full_sort() {
        let mut b = IndexBuilder::with_capacity(300);
        for i in 0..300usize {
            b.push_path(
                &format!("/d/f{i:03}.pdf"),
                KIND_DOCUMENT,
                (i * 13 % 300) as u64,
                (i * 7 % 300) as i64,
            );
        }
        let store = b.finish();
        for spec in [
            SortSpec::new(SortField::Name, true),
            SortSpec::new(SortField::Name, false),
            SortSpec::new(SortField::Mtime, true),
            SortSpec::new(SortField::Mtime, false),
            SortSpec::new(SortField::Size, true),
            SortSpec::new(SortField::Size, false),
        ] {
            let full = search_default(&store, "pdf", KIND_ALL, 300, spec);
            let full_names = names(&full);
            for limit in [1usize, 2, 5, 17, 50] {
                let got = names(&search_default(&store, "pdf", KIND_ALL, limit, spec));
                assert_eq!(got, &full_names[..limit]);
            }
        }
    }

    #[test]
    fn pinyin_search_highlights_and_mixed_terms() {
        let store = build_store(&[
            ("/storage/Users/currentUser/Documents/2026年度报告.docx", KIND_DOCUMENT, 100, 500),
            ("/storage/Users/currentUser/Documents/银行流水.xlsx", KIND_DOCUMENT, 200, 400),
            ("/storage/Users/currentUser/Documents/bg.png", KIND_IMAGE, 50, 300),
        ]);

        // 全拼 & 首字母 & 多音字
        let r_full = search_default(&store, "baogao", KIND_ALL, 10, SortSpec::new(SortField::Relevance, false));
        assert_eq!(r_full.hits.len(), 1);
        assert_eq!(r_full.hits[0].name, "2026年度报告.docx");

        // 混搜 "2026 bg" 命中 "2026年度报告.docx" 并高亮 "2026" 和 "报告"
        let r_mix = search_default(&store, "2026 bg", KIND_ALL, 10, SortSpec::new(SortField::Relevance, false));
        assert_eq!(r_mix.hits.len(), 1);
        assert_eq!(r_mix.hits[0].name, "2026年度报告.docx");
        let ranges: Vec<(usize, usize)> = r_mix.hits[0].ranges.iter().map(|r| (r.start, r.end)).collect();
        assert_eq!(ranges, vec![(0, 4), (6, 8)]);

        // 多音字 "银行"
        let r_yh = search_default(&store, "yinhang", KIND_ALL, 10, SortSpec::new(SortField::Relevance, false));
        let r_yx = search_default(&store, "yinxing", KIND_ALL, 10, SortSpec::new(SortField::Relevance, false));
        assert_eq!(r_yh.hits.len(), 1);
        assert_eq!(r_yx.hits.len(), 1);

        // 字面命中 bg.png 排在拼音命中 2026年度报告.docx 之前
        let r_bg = search_default(&store, "bg", KIND_ALL, 10, SortSpec::new(SortField::Relevance, false));
        assert_eq!(r_bg.hits[0].name, "bg.png");
    }

    #[test]
    fn relevance_hierarchy_frecency_and_empty_fallback() {
        let store = build_store(&[
            ("/a/b/c/d/e/f/g/2025_report_old.pdf", KIND_DOCUMENT, 10, 100),
            ("/storage/Users/currentUser/Desktop/report.pdf", KIND_DOCUMENT, 10, 200),
            ("/storage/Users/currentUser/Documents/report_v2.pdf", KIND_DOCUMENT, 10, 300),
            ("/storage/Users/currentUser/Download/report.pdf", KIND_DOCUMENT, 10, 400),
        ]);

        // 空查询在 Relevance 下回退到 Mtime 降序
        let empty = search_default(&store, "", KIND_ALL, 10, SortSpec::new(SortField::Relevance, false));
        assert_eq!(empty.hits[0].mtime, 400);

        // 给 Download/report.pdf 加极高 Frecency，它和 Desktop/report.pdf 同为 Exact，应击败后者
        let mut frec = rustc_hash::FxHashMap::default();
        frec.insert("/storage/Users/currentUser/Download/report.pdf".to_string(), 5.0);
        let ctx = RankContext { frecency: frec };
        let res = search_with_rank(
            &store,
            0,
            "report",
            KIND_ALL,
            10,
            SortSpec::new(SortField::Relevance, false),
            &[],
            &ctx,
        );
        assert_eq!(res.hits[0].path, "/storage/Users/currentUser/Download/report.pdf");
        assert_eq!(res.hits[1].path, "/storage/Users/currentUser/Desktop/report.pdf");
        assert_eq!(res.hits[2].name, "report_v2.pdf");
        assert_eq!(res.hits[3].name, "2025_report_old.pdf");
    }

    #[test]
    fn memory_budget_200k_entries() {
        let mut b = IndexBuilder::with_capacity(200_000);
        // 模拟真实桌面分布：大量重复常见文件名 + 部分中文文件名
        let templates = ["index.ts", "README.md", "package.json", "年度报告.docx", "项目进度_v2.xlsx", "架构设计方案.pdf"];
        for i in 0..200_000usize {
            let dir = format!("/storage/Users/currentUser/Work/proj_{}", i / 20);
            let name = if i % 5 == 0 {
                format!("{}_{}", i % 5000, templates[i % templates.len()])
            } else {
                templates[i % templates.len()].to_string()
            };
            b.push_path(&format!("{dir}/{name}"), KIND_DOCUMENT, i as u64, 1_700_000_000);
        }
        let store = b.finish();
        let bytes = store.approx_heap_bytes();
        // 20 万条含去重名池 + char_mask + 拼音索引，总堆内存应控制在 ≤ 21 MB（旧版约 16MB，增量 ≤ +5MB）
        assert!(
            bytes <= 21 * 1024 * 1024,
            "200k IndexStore heap too large: {} bytes ({:.2} MB)",
            bytes,
            bytes as f64 / (1024.0 * 1024.0)
        );
    }

    #[test]
    fn unified_syntax_and_similar_only_exclusion() {
        let now = 1_760_000_000i64;
        let store = build_store(&[
            ("/docs/q4/report.pdf", KIND_DOCUMENT, 20 * 1024 * 1024, now - 3600),
            ("/docs/q4/AnnualReport.docx", KIND_DOCUMENT, 5 * 1024 * 1024, now - 86400 * 10),
            ("/images/photo.png", KIND_IMAGE, 2 * 1024 * 1024, now - 100),
            ("/docs/报告.docx", KIND_DOCUMENT, 1024, now - 100),
            ("/docs/folder_only", KIND_FOLDER, 0, now - 100),
        ]);

        // ext + size + dm + dir/name
        let r = search_with_options(
            &store,
            0,
            &SearchOptions {
                query: "docs/report ext:pdf size:>10mb dm:7d",
                type_mask: KIND_ALL,
                limit: 10,
                spec: SortSpec::new(SortField::Relevance, false),
                exts: &[],
                mode: SearchMode::Primary,
                now_sec: now,
                utc_offset_sec: 0,
                rank_ctx: &RankContext::empty(),
                within: None,
                collect_matched: false,
                cancel: None,
                overlay: None,
            },
        );
        assert_eq!(names(&r), vec!["report.pdf"]);

        // 'exact 关闭拼音
        let r_strict = search_with_options(
            &store,
            0,
            &SearchOptions {
                query: "'baogao",
                type_mask: KIND_ALL,
                limit: 10,
                spec: SortSpec::new(SortField::Relevance, false),
                exts: &[],
                mode: SearchMode::Primary,
                now_sec: now,
                utc_offset_sec: 0,
                rank_ctx: &RankContext::empty(),
                within: None,
                collect_matched: false,
                cancel: None,
                overlay: None,
            },
        );
        assert!(r_strict.hits.is_empty());

        // SimilarOnly ("rprt") 命中 report.pdf 与 AnnualReport.docx
        let r_sim = search_with_options(
            &store,
            0,
            &SearchOptions {
                query: "rprt",
                type_mask: KIND_ALL,
                limit: 10,
                spec: SortSpec::new(SortField::Relevance, false),
                exts: &[],
                mode: SearchMode::SimilarOnly,
                now_sec: now,
                utc_offset_sec: 0,
                rank_ctx: &RankContext::empty(),
                within: None,
                collect_matched: false,
                cancel: None,
                overlay: None,
            },
        );
        assert_eq!(names(&r_sim), vec!["report.pdf", "AnnualReport.docx"]);

        // SimilarOnly ("rep") 严格排除 Primary 已命中的 report.pdf / AnnualReport.docx，只保留跳字命中的 r_e_p.txt
        let store2 = build_store(&[
            ("/docs/report.pdf", KIND_DOCUMENT, 10, now),
            ("/docs/r_e_p.txt", KIND_DOCUMENT, 10, now),
        ]);
        let r_sim2 = search_with_options(
            &store2,
            0,
            &SearchOptions {
                query: "rep",
                type_mask: KIND_ALL,
                limit: 10,
                spec: SortSpec::new(SortField::Relevance, false),
                exts: &[],
                mode: SearchMode::SimilarOnly,
                now_sec: now,
                utc_offset_sec: 0,
                rank_ctx: &RankContext::empty(),
                within: None,
                collect_matched: false,
                cancel: None,
                overlay: None,
            },
        );
        assert_eq!(names(&r_sim2), vec!["r_e_p.txt"]);
    }

    #[test]
    fn incremental_narrowing_matches_full_scan_and_cancellation_aborts() {
        let store = build_store(&[
            ("/a/project_alpha.rs", KIND_DOCUMENT, 10, 100),
            ("/a/project_beta.rs", KIND_DOCUMENT, 20, 200),
            ("/a/profile.txt", KIND_DOCUMENT, 30, 300),
            ("/a/pro_notes.md", KIND_DOCUMENT, 40, 400),
        ]);

        let first = search_with_options(
            &store,
            0,
            &SearchOptions {
                query: "pro",
                type_mask: KIND_ALL,
                limit: 10,
                spec: SortSpec::new(SortField::Relevance, false),
                exts: &[],
                mode: SearchMode::Primary,
                now_sec: 1000,
                utc_offset_sec: 0,
                rank_ctx: &RankContext::empty(),
                within: None,
                collect_matched: true,
                cancel: None,
                overlay: None,
            },
        );
        let within = first.matched_ids.expect("should collect matched ids");

        let narrowed = search_with_options(
            &store,
            0,
            &SearchOptions {
                query: "project",
                type_mask: KIND_ALL,
                limit: 10,
                spec: SortSpec::new(SortField::Relevance, false),
                exts: &[],
                mode: SearchMode::Primary,
                now_sec: 1000,
                utc_offset_sec: 0,
                rank_ctx: &RankContext::empty(),
                within: Some(&within),
                collect_matched: false,
                cancel: None,
                overlay: None,
            },
        );
        let full = search_with_options(
            &store,
            0,
            &SearchOptions {
                query: "project",
                type_mask: KIND_ALL,
                limit: 10,
                spec: SortSpec::new(SortField::Relevance, false),
                exts: &[],
                mode: SearchMode::Primary,
                now_sec: 1000,
                utc_offset_sec: 0,
                rank_ctx: &RankContext::empty(),
                within: None,
                collect_matched: false,
                cancel: None,
                overlay: None,
            },
        );
        assert_eq!(names(&narrowed), names(&full));
        assert_eq!(narrowed.total_matched, full.total_matched);

        // 取消标志置位立即中止
        let cancelled = search_with_options(
            &store,
            0,
            &SearchOptions {
                query: "pro",
                type_mask: KIND_ALL,
                limit: 10,
                spec: SortSpec::new(SortField::Relevance, false),
                exts: &[],
                mode: SearchMode::Primary,
                now_sec: 1000,
                utc_offset_sec: 0,
                rank_ctx: &RankContext::empty(),
                within: None,
                collect_matched: false,
                cancel: Some(&|| true),
                overlay: None,
            },
        );
        assert!(cancelled.cancelled);
        assert!(cancelled.hits.is_empty());
    }

    #[test]
    fn overlay_hides_removed_and_merges_added_into_search() {
        let store = build_store(&[
            ("/docs/old_report.pdf", KIND_DOCUMENT, 10, 100),
            ("/docs/keep_report.pdf", KIND_DOCUMENT, 20, 200),
        ]);
        let mut ov = Overlay::new();
        ov.record_removed("/docs/old_report.pdf");
        ov.record_added("/docs/new_report.pdf".to_string(), KIND_DOCUMENT, 30, 300);

        let res = search_with_options(
            &store,
            0,
            &SearchOptions {
                query: "report",
                type_mask: KIND_ALL,
                limit: 10,
                spec: SortSpec::new(SortField::Mtime, false),
                exts: &[],
                mode: SearchMode::Primary,
                now_sec: 1000,
                utc_offset_sec: 0,
                rank_ctx: &RankContext::empty(),
                within: None,
                collect_matched: false,
                cancel: None,
                overlay: Some(&ov),
            },
        );
        assert_eq!(names(&res), vec!["new_report.pdf", "keep_report.pdf"]);
        assert_eq!(res.total_matched, 2);
    }

    #[test]
    fn overlay_merge_preserves_primary_relevance_order() {
        let store = build_store(&[
            ("/docs/report.pdf", KIND_DOCUMENT, 10, 100),
            ("/docs/report_2026.pdf", KIND_DOCUMENT, 10, 100),
            ("/docs/annual_report.pdf", KIND_DOCUMENT, 10, 100),
        ]);
        let mut ov = Overlay::new();
        ov.record_added("/docs/my_report_copy.pdf".to_string(), KIND_DOCUMENT, 10, 200);

        let res = search_with_options(
            &store,
            0,
            &SearchOptions {
                query: "report",
                type_mask: KIND_ALL,
                limit: 10,
                spec: SortSpec::new(SortField::Relevance, false),
                exts: &[],
                mode: SearchMode::Primary,
                now_sec: 1000,
                utc_offset_sec: 0,
                rank_ctx: &RankContext::empty(),
                within: None,
                collect_matched: false,
                cancel: None,
                overlay: Some(&ov),
            },
        );
        let got = names(&res);
        assert_eq!(got[0], "report.pdf", "Exact primary hit must stay first after overlay merge");
        assert_eq!(got[1], "report_2026.pdf", "Prefix primary hit must stay before Contains overlay hit");
    }

    #[test]
    fn empty_ext_intersection_returns_empty() {
        let store = build_store(&[
            ("/docs/a.pdf", KIND_DOCUMENT, 10, 100),
            ("/docs/b.docx", KIND_DOCUMENT, 10, 100),
        ]);
        let ui_exts = vec!["pdf".to_string()];
        let res = search(
            &store,
            0,
            "ext:docx",
            KIND_ALL,
            10,
            SortSpec::new(SortField::Relevance, false),
            &ui_exts,
        );
        assert_eq!(res.total_matched, 0);
        assert!(res.hits.is_empty());
    }

    #[test]
    fn multi_token_exact_and_prefix_respect_query_order() {
        let store = build_store(&[
            ("/docs/q4 report.pdf", KIND_DOCUMENT, 10, 100),
            ("/docs/report q4.pdf", KIND_DOCUMENT, 10, 100),
            ("/docs/q4 report draft.pdf", KIND_DOCUMENT, 10, 100),
        ]);
        let res = search(
            &store,
            0,
            "q4 report",
            KIND_ALL,
            10,
            SortSpec::new(SortField::Relevance, false),
            &[],
        );
        let got = names(&res);
        assert_eq!(got[0], "q4 report.pdf", "exact multi-token match in query order must rank #1");
        assert_eq!(got[1], "q4 report draft.pdf", "prefix matching first query token must beat non-prefix");
    }

    #[test]
    fn size_lt_zero_and_dm_huge_do_not_match_or_panic() {
        let store = build_store(&[
            ("/docs/empty.txt", KIND_DOCUMENT, 0, 100),
            ("/docs/nonempty.txt", KIND_DOCUMENT, 10, 100),
        ]);
        let res = search(&store, 0, "size:<0", KIND_ALL, 10, SortSpec::new(SortField::Name, true), &[]);
        assert_eq!(res.total_matched, 0);

        let res_dm = search(&store, 0, "dm:9999999999999999d", KIND_ALL, 10, SortSpec::new(SortField::Name, true), &[]);
        assert_eq!(res_dm.total_matched, 0);
    }

    #[test]
    fn in_dir_prefix_scopes_results_strictly_under_selected_root() {
        let store = build_store(&[
            ("/storage/Users/currentUser/Desktop/a.txt", KIND_DOCUMENT, 10, 100),
            ("/storage/Users/currentUser/Desktop/sub/b.txt", KIND_DOCUMENT, 10, 100),
            ("/storage/Users/currentUser/Desktop2/c.txt", KIND_DOCUMENT, 10, 100),
            ("/storage/Users/currentUser/Documents/d.txt", KIND_DOCUMENT, 10, 100),
        ]);
        let res = search(
            &store,
            0,
            "in:\"/storage/Users/currentUser/Desktop\"",
            KIND_ALL,
            10,
            SortSpec::new(SortField::Name, true),
            &[],
        );
        assert_eq!(names(&res), vec!["a.txt", "b.txt"]);
        assert_eq!(res.total_matched, 2);
    }

    fn search_at(
        store: &IndexStore,
        query: &str,
        spec: SortSpec,
        now: i64,
        mode: SearchMode,
    ) -> QueryResult {
        search_with_options(
            store,
            0,
            &SearchOptions {
                query,
                type_mask: KIND_ALL,
                limit: 50,
                spec,
                exts: &[],
                mode,
                now_sec: now,
                utc_offset_sec: 0,
                rank_ctx: &RankContext::empty(),
                within: None,
                collect_matched: false,
                cancel: None,
                overlay: None,
            },
        )
    }

    fn hit_range_texts(hit: &SearchHit) -> Vec<String> {
        hit.ranges
            .iter()
            .map(|r| {
                let units: Vec<u16> = hit
                    .name
                    .encode_utf16()
                    .skip(r.start)
                    .take(r.end.saturating_sub(r.start))
                    .collect();
                String::from_utf16(&units).unwrap()
            })
            .collect()
    }

    #[test]
    fn repeated_filters_intersect_and_never_expand_results() {
        let now = 1_760_000_000i64;
        let fifteen_mb = 15 * 1024 * 1024;
        let store = build_store(&[
            ("/rootA/report_a.txt", KIND_DOCUMENT, fifteen_mb, now - 100),
            ("/rootA/sub/report_sub.txt", KIND_DOCUMENT, fifteen_mb, now - 100),
            ("/rootAB/report_ab.txt", KIND_DOCUMENT, fifteen_mb, now - 100),
            ("/rootB/report_b.txt", KIND_DOCUMENT, fifteen_mb, now - 100),
            ("/rootB/small_b.txt", KIND_DOCUMENT, 1024, now - 100),
            ("/rootB/img.png", KIND_IMAGE, 1024, now - 100),
            ("/rootB/folder", KIND_FOLDER, 0, now - 100),
        ]);
        let rel = SortSpec::new(SortField::Relevance, false);
        let name_asc = SortSpec::new(SortField::Name, true);

        // size 交集：两个条件都生效，而不是后写的 `<20mb` 覆盖 `>10mb`。
        let r = search_at(&store, "size:>10mb size:<20mb", name_asc, now, SearchMode::Primary);
        assert_eq!(r.total_matched, 4);
        assert!(names(&r).iter().all(|n| n.starts_with("report_")));

        // 不相交 size / 反向区间 => 空，且不被交换扩大。
        assert_eq!(search_at(&store, "size:>10mb size:<5mb", name_asc, now, SearchMode::Primary).total_matched, 0);
        assert_eq!(search_at(&store, "size:50mb..1mb", name_asc, now, SearchMode::Primary).total_matched, 0);
        assert_eq!(search_at(&store, "size:50mb..1mb report", name_asc, now, SearchMode::Primary).total_matched, 0);

        // dm 交集：today ∩ yesterday 为空。
        assert_eq!(search_at(&store, "dm:today dm:yesterday", name_asc, now, SearchMode::Primary).total_matched, 0);

        // in: 交集：无公共前缀 => 空；即使 /rootB 下有 report 也不得回退成只保留 B。
        let r = search_at(&store, "in:\"/rootA\" in:\"/rootB\" report", name_asc, now, SearchMode::Primary);
        assert_eq!(r.total_matched, 0, "activeRoot /rootA + typed /rootB must be empty");
        let r = search_at(&store, "in:\"/rootA\" in:\"/rootAB\"", name_asc, now, SearchMode::Primary);
        assert_eq!(r.total_matched, 0, "component prefix only: /rootA does not contain /rootAB");
        let r = search_at(&store, "in:\"/rootA\" in:\"/rootA/sub\"", name_asc, now, SearchMode::Primary);
        assert_eq!(names(&r), vec!["report_sub.txt"]);
        let r = search_at(&store, "in:\"/rootA\"", name_asc, now, SearchMode::Primary);
        assert_eq!(names(&r), vec!["report_a.txt", "report_sub.txt"]);
        assert!(!names(&r).contains(&"report_ab.txt".to_string()));

        // file:/folder: 冲突 => 空；单独 folder: 仍正常。
        assert_eq!(search_at(&store, "file: folder:", name_asc, now, SearchMode::Primary).total_matched, 0);
        assert_eq!(search_at(&store, "folder: file:", name_asc, now, SearchMode::Primary).total_matched, 0);
        assert_eq!(search_at(&store, "size:>1kb folder:", name_asc, now, SearchMode::Primary).total_matched, 0);
        let r = search_at(&store, "folder:", name_asc, now, SearchMode::Primary);
        assert_eq!(names(&r), vec!["folder"]);

        // type: 重复仍是并集。
        let r = search_at(&store, "type:image type:doc", name_asc, now, SearchMode::Primary);
        assert_eq!(r.total_matched, 6, "5 docs + 1 image");
        assert!(names(&r).contains(&"img.png".to_string()));
        assert!(names(&r).contains(&"report_a.txt".to_string()));

        // 交集命中的 size 仍可与关键词/目录组合。
        let r = search_at(&store, "report size:>10mb size:<20mb", rel, now, SearchMode::Primary);
        assert_eq!(r.total_matched, 4);
    }

    #[test]
    fn parser_edge_cases_in_search() {
        // 2026-03-01 01:00:00 UTC
        let mar1 = 1_772_323_200i64;
        let now = mar1 + 3600;
        let feb28 = 1_772_236_800i64 + 3600; // 2026-02-28 01:00 UTC
        let store = build_store(&[
            ("/docs/feb28.txt", KIND_DOCUMENT, 100, feb28),
            ("/docs/mar01.txt", KIND_DOCUMENT, 100, mar1 + 60),
            ("/docs/future.txt", KIND_DOCUMENT, 100, now + 100_000),
            ("/docs/recent.txt", KIND_DOCUMENT, 100, now - 100),
            ("/docs/photo.png", KIND_IMAGE, 100, now - 100),
            ("/docs/photo.jpg", KIND_IMAGE, 100, now - 100),
            ("/docs/report.pdf", KIND_DOCUMENT, 100, now - 100),
            ("/docs/ten.bin", KIND_DOCUMENT, 10 * 1024 * 1024, now - 100),
        ]);
        let name_asc = SortSpec::new(SortField::Name, true);

        // 尾部分隔符不再让整条 type: 失效。
        let r = search_at(&store, "type:image;", name_asc, now, SearchMode::Primary);
        assert_eq!(names(&r), vec!["photo.jpg", "photo.png"]);
        let r = search_at(&store, "ext:pdf;", name_asc, now, SearchMode::Primary);
        assert_eq!(names(&r), vec!["report.pdf"]);

        // 空 ext:/ext:; 不得变成“无过滤=全部命中”，应零命中。
        for q in ["ext:", "ext:;", "type:", "type:;"] {
            let r = search_at(&store, q, name_asc, now, SearchMode::Primary);
            assert_eq!(r.total_matched, 0, "query {q:?} must not return all files");
            assert!(r.hits.is_empty());
        }

        // 不存在的日历日期被拒绝（不会进位到 3 月 3 日而命中 mar01）。
        let r = search_at(&store, "dm:2026-02-31", name_asc, now, SearchMode::Primary);
        assert_eq!(r.total_matched, 0);
        assert!(names(&r).is_empty());
        let r = search_at(&store, "dm:2026-02-28", name_asc, now, SearchMode::Primary);
        assert_eq!(names(&r), vec!["feb28.txt"]);

        // 相对时间上界为 now：未来 mtime 不命中。
        let r = search_at(&store, "dm:24h", name_asc, now, SearchMode::Primary);
        assert!(names(&r).contains(&"recent.txt".to_string()));
        assert!(!names(&r).contains(&"future.txt".to_string()), "future mtime must not match dm:24h");

        // 反向 size 拒绝/空，合法闭区间边界保留。
        assert_eq!(search_at(&store, "size:50mb..1mb", name_asc, now, SearchMode::Primary).total_matched, 0);
        let r = search_at(&store, "size:10mb..10mb", name_asc, now, SearchMode::Primary);
        assert_eq!(names(&r), vec!["ten.bin"]);
    }

    #[test]
    fn pinyin_boundary_and_third_reading_in_search() {
        let store = build_store(&[
            ("/docs/长沙.txt", KIND_DOCUMENT, 10, 100),
            ("/docs/银行流水.xlsx", KIND_DOCUMENT, 10, 100),
            ("/docs/项目进度.xlsx", KIND_DOCUMENT, 10, 100),
            ("/docs/小明.txt", KIND_DOCUMENT, 10, 100),
            ("/docs/西安.txt", KIND_DOCUMENT, 10, 100),
            ("/docs/着陆.txt", KIND_DOCUMENT, 10, 100),
        ]);
        let rel = SortSpec::new(SortField::Relevance, false);

        // `hang` 只应命中“银行”（yinhang），绝不能命中“长沙”（chang 内部）。
        let r = search_default(&store, "hang", KIND_ALL, 20, rel);
        assert_eq!(names(&r), vec!["银行流水.xlsx"]);
        let r = search_default(&store, "an", KIND_ALL, 20, rel);
        assert_eq!(names(&r), vec!["西安.txt"], "an must not match inside xiang (项目)");
        let r = search_default(&store, "xiang", KIND_ALL, 20, rel);
        assert_eq!(names(&r), vec!["项目进度.xlsx"]);
        let r = search_default(&store, "changsha", KIND_ALL, 20, rel);
        assert_eq!(names(&r), vec!["长沙.txt"]);

        // 合法的 xiaoming 全拼/首字母/后缀音节仍可命中。
        let r = search_default(&store, "xiaoming", KIND_ALL, 20, rel);
        assert_eq!(names(&r), vec!["小明.txt"]);
        let r = search_default(&store, "ming", KIND_ALL, 20, rel);
        assert_eq!(names(&r), vec!["小明.txt"]);
        assert_eq!(hit_range_texts(&r.hits[0]), vec!["明"]);
        let r = search_default(&store, "xm", KIND_ALL, 20, rel);
        assert!(names(&r).contains(&"小明.txt".to_string()));

        // 第三读音 zhuolu：命中且高亮“着陆”（此前 ranges 为空）。
        let r = search_default(&store, "zhuolu", KIND_ALL, 20, rel);
        assert_eq!(names(&r), vec!["着陆.txt"]);
        assert_eq!(r.hits[0].ranges.len(), 1, "zhuolu match must be highlighted");
        assert_eq!((r.hits[0].ranges[0].start, r.hits[0].ranges[0].end), (0, 2));
        assert_eq!(hit_range_texts(&r.hits[0]), vec!["着陆"]);
    }

    #[test]
    fn similar_only_main_and_overlay_score_the_same_original_name() {
        // 主索引里的 AnnualReport.pdf 必须保留驼峰加分；否则同名的 Overlay 条目会凭
        // 原始名驼峰加分排到前面。两条路径分数相等时按更短路径（/main 优先）排序。
        let store = build_store(&[("/main/AnnualReport.pdf", KIND_DOCUMENT, 100, 100)]);
        let mut ov = Overlay::new();
        ov.record_added("/overlay/AnnualReport.pdf".to_string(), KIND_DOCUMENT, 100, 100);
        let res = search_with_options(
            &store,
            0,
            &SearchOptions {
                query: "rprt",
                type_mask: KIND_ALL,
                limit: 10,
                spec: SortSpec::new(SortField::Relevance, false),
                exts: &[],
                mode: SearchMode::SimilarOnly,
                now_sec: 1000,
                utc_offset_sec: 0,
                rank_ctx: &RankContext::empty(),
                within: None,
                collect_matched: false,
                cancel: None,
                overlay: Some(&ov),
            },
        );
        assert_eq!(res.total_matched, 2);
        let paths: Vec<&str> = res.hits.iter().map(|h| h.path.as_str()).collect();
        assert_eq!(
            paths,
            vec!["/main/AnnualReport.pdf", "/overlay/AnnualReport.pdf"],
            "main-index hit must keep the camelCase fuzzy bonus and tie with Overlay"
        );
        assert_eq!(res.hits[0].name, "AnnualReport.pdf");
        assert_eq!(res.hits[1].name, "AnnualReport.pdf");
        // 高亮仍在 Top-K 阶段生成，且两侧一致（相邻的 r、t 合并为一个区间 => 3 段）。
        for hit in &res.hits {
            assert_eq!(hit.ranges.len(), 3, "r,p,rt highlighted for both sources");
        }
    }

    #[test]
    fn similar_only_ignores_requested_sort_and_ranks_main_overlay_consistently() {
        // 四个候选模糊分数完全相同（同形后缀 rxpxrxt、r 在 _ 后），因此最终顺序只由
        // 路径长度 + 路径字典序的 tie-breaker 决定：/b、/q、/z 等长（16）且 b < q < z，
        // /a_long_dir 更长（25）=> 相关度顺序固定为 b, q, z, a_long。
        // 而 Name/Mtime/Size 的升/降序均是别的顺序；Overlay 的 /q 必须按同一排序键参与，
        // 不能被当成 Contains/0 或放到末尾。
        let store = build_store(&[
            ("/z/z_rxpxrxt.txt", KIND_DOCUMENT, 300, 100),
            ("/a_long_dir/a_rxpxrxt.txt", KIND_DOCUMENT, 100, 300),
            ("/b/b_rxpxrxt.txt", KIND_DOCUMENT, 50, 400),
        ]);
        let mut ov = Overlay::new();
        ov.record_added("/q/q_rxpxrxt.txt".to_string(), KIND_DOCUMENT, 200, 200);

        let run = |spec: SortSpec, limit: usize, overlay: Option<&Overlay>| {
            search_with_options(
                &store,
                0,
                &SearchOptions {
                    query: "rprt",
                    type_mask: KIND_ALL,
                    limit,
                    spec,
                    exts: &[],
                    mode: SearchMode::SimilarOnly,
                    now_sec: 1000,
                    utc_offset_sec: 0,
                    rank_ctx: &RankContext::empty(),
                    within: None,
                    collect_matched: false,
                    cancel: None,
                    overlay,
                },
            )
        };
        let specs = [
            SortSpec::new(SortField::Name, true),
            SortSpec::new(SortField::Name, false),
            SortSpec::new(SortField::Mtime, true),
            SortSpec::new(SortField::Mtime, false),
            SortSpec::new(SortField::Size, true),
            SortSpec::new(SortField::Size, false),
        ];
        let main_only_expected = vec![
            "/b/b_rxpxrxt.txt",
            "/z/z_rxpxrxt.txt",
            "/a_long_dir/a_rxpxrxt.txt",
        ];
        let merged_expected = vec![
            "/b/b_rxpxrxt.txt",
            "/q/q_rxpxrxt.txt",
            "/z/z_rxpxrxt.txt",
            "/a_long_dir/a_rxpxrxt.txt",
        ];
        for spec in specs {
            let main_only = run(spec, 10, None);
            let paths: Vec<&str> = main_only.hits.iter().map(|h| h.path.as_str()).collect();
            assert_eq!(
                paths, main_only_expected,
                "SimilarOnly main-only must stay relevance-ranked for {spec:?}"
            );

            let merged = run(spec, 10, Some(&ov));
            assert_eq!(merged.total_matched, 4);
            let paths: Vec<&str> = merged.hits.iter().map(|h| h.path.as_str()).collect();
            assert_eq!(
                paths, merged_expected,
                "SimilarOnly merged main+Overlay must share relevance ranking for {spec:?}"
            );
            for hit in &merged.hits {
                assert!(!hit.ranges.is_empty(), "Top-K fuzzy highlight must exist");
            }

            // 截断也必须先按相关度选 Top-K：/q 是 Overlay 条目，前二应为 b、q。
            let top2 = run(spec, 2, Some(&ov));
            let paths: Vec<&str> = top2.hits.iter().map(|h| h.path.as_str()).collect();
            assert_eq!(
                paths,
                vec!["/b/b_rxpxrxt.txt", "/q/q_rxpxrxt.txt"],
                "SimilarOnly Top-K selection must use relevance for {spec:?}"
            );
            assert_eq!(top2.total_matched, 4);
        }
    }

    #[test]
    fn direct_scan_and_first_pass_produce_identical_results_for_short_queries() {
        let mut b = IndexBuilder::with_capacity(64);
        for i in 0..32 {
            b.push_path(
                &format!("/docs/alpha_{i:02}.txt"),
                KIND_DOCUMENT,
                100 + i as u64,
                1_700_000_000 + i as i64,
            );
            b.push_path(
                &format!("/notes/报告_{i:02}.docx"),
                KIND_DOCUMENT,
                200 + i as u64,
                1_700_001_000 + i as i64,
            );
        }
        b.push_path("/misc/beta.pdf", KIND_DOCUMENT, 50, 1_700_002_000);
        let store = b.finish();

        for q in ["a", "bg", "al", "报告", "a ext:txt"] {
            for mode in [SearchMode::Primary, SearchMode::SimilarOnly] {
                let run = |force_first: bool| {
                    FORCE_FIRST_PASS.with(|c| c.set(Some(force_first)));
                    let res = search_with_options(
                        &store,
                        0,
                        &SearchOptions {
                            query: q,
                            type_mask: KIND_ALL,
                            limit: 20,
                            spec: SortSpec::new(SortField::Relevance, false),
                            exts: &[],
                            mode,
                            now_sec: 1_700_003_000,
                            utc_offset_sec: 0,
                            rank_ctx: &RankContext::empty(),
                            within: None,
                            collect_matched: true,
                            cancel: None,
                            overlay: None,
                        },
                    );
                    FORCE_FIRST_PASS.with(|c| c.set(None));
                    res
                };
                let with_first = run(true);
                let direct = run(false);
                assert_eq!(with_first.total_matched, direct.total_matched, "q={q} mode={mode:?}");
                assert_eq!(with_first.matched_ids, direct.matched_ids, "q={q} mode={mode:?}");
                let p1: Vec<_> = with_first
                    .hits
                    .iter()
                    .map(|h| (h.path.as_str(), h.ranges.iter().map(|r| (r.start, r.end)).collect::<Vec<_>>()))
                    .collect();
                let p2: Vec<_> = direct
                    .hits
                    .iter()
                    .map(|h| (h.path.as_str(), h.ranges.iter().map(|r| (r.start, r.end)).collect::<Vec<_>>()))
                    .collect();
                assert_eq!(p1, p2, "q={q} mode={mode:?}");
            }
        }
    }
}
