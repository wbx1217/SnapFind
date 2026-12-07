use crate::file_kind::{KIND_ALL, KIND_FOLDER};
use crate::model::{IndexStore, MatchRange, SearchHit};
use crate::text::{byte_span_to_utf16, tokenize};
use memchr::{memchr, memmem};
use std::cmp::Ordering;
use std::collections::BinaryHeap;

/// 排序字段。数值编码跨 NAPI 边界，比字符串省心。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SortField {
    Name = 0,
    Mtime = 1,
    Size = 2,
}

impl SortField {
    pub fn from_u32(v: u32) -> Self {
        match v {
            1 => SortField::Mtime,
            2 => SortField::Size,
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

/// 流式有界 Top-K 选择器：边扫边维护至多 `limit` 个最优元素，
/// **完全不需要先收集一个几十万长的 `matched: Vec<usize>`**！
///
/// 使用 `BinaryHeap::peek_mut()` 原地替换堆顶，每次淘汰只做 1 次 `sift_down`
/// （旧版 `pop` + `push` 要做两次堆调整）。
enum TopK<'a> {
    Name(BinaryHeap<NameHeapEntry<'a>>),
    Mtime(BinaryHeap<HeapEntry<'a, i64>>),
    Size(BinaryHeap<HeapEntry<'a, u64>>),
}

impl<'a> TopK<'a> {
    fn new(spec: SortSpec, limit: usize, max_entries: usize) -> Self {
        let cap = limit.min(max_entries).saturating_add(1);
        match spec.field {
            SortField::Name => TopK::Name(BinaryHeap::with_capacity(cap)),
            SortField::Mtime => TopK::Mtime(BinaryHeap::with_capacity(cap)),
            SortField::Size => TopK::Size(BinaryHeap::with_capacity(cap)),
        }
    }

    #[inline]
    fn push(&mut self, store: &'a IndexStore, idx: usize, limit: usize, asc: bool) {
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
                let (_, mtime) = store.metas[idx].load();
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
                let (size, _) = store.metas[idx].load();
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
        }
    }

    fn into_sorted_indices(self) -> Vec<usize> {
        match self {
            TopK::Name(heap) => heap.into_sorted_vec().into_iter().map(|e| e.idx).collect(),
            TopK::Mtime(heap) => heap.into_sorted_vec().into_iter().map(|e| e.idx).collect(),
            TopK::Size(heap) => heap.into_sorted_vec().into_iter().map(|e| e.idx).collect(),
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

/// 类型 + 后缀两道过滤。
#[inline]
fn pass_filters(store: &IndexStore, idx: usize, type_mask: u32, exts: &[String]) -> bool {
    let kind = store.kind(idx);
    if type_mask != KIND_ALL && (kind & type_mask) == 0 {
        return false;
    }
    if exts.is_empty() {
        return true;
    }
    if (kind & KIND_FOLDER) != 0 {
        return false;
    }
    let lower = store.name_lower(idx);
    let bytes = lower.as_bytes();
    exts.iter().any(|ext| {
        let n = ext.len();
        if n == 0 || bytes.len() <= n {
            return false;
        }
        bytes[bytes.len() - n - 1] == b'.' && lower.ends_with(ext.as_str())
    })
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

/// 在紧凑 `IndexStore` 上执行查询：
/// - 零 `Arc::clone`、零 `matched: Vec<usize>` 扩容、边扫边维护大小 ≤ `limit`（默认 200）的 Top-K 堆；
/// - Token 按字节长度降序排列，最长/最稀有词优先短路；
/// - 仅对最终入选的 ≤ `limit` 条拼装完整路径与 UTF-16 高亮区间。
pub fn search(
    store: &IndexStore,
    gen: u64,
    query: &str,
    type_mask: u32,
    limit: usize,
    spec: SortSpec,
    exts: &[String],
) -> QueryResult {
    let mut tokens = tokenize(query);
    // 长 token 选择性更高（中文单字 3B、长词更稀有），放最前面能最快短路。
    tokens.sort_by_key(|a| std::cmp::Reverse(a.len()));

    // 防御直接调用 Rust API 时传入未归一化的后缀（如 "PDF" / ".pdf"）。
    // 若已全部归一化（来自 FFI 边界），零分配直接借用；保留空串语义（非空列表中的空串不匹配任何文件）。
    let normalized_owned: Vec<String>;
    let exts: &[String] = if exts.iter().any(|e| {
        e.starts_with('.')
            || e.starts_with('*')
            || e.ends_with('.')
            || e.bytes()
                .any(|b| b.is_ascii_uppercase() || b.is_ascii_whitespace())
    }) {
        normalized_owned = exts
            .iter()
            .map(|e| {
                e.trim()
                    .to_ascii_lowercase()
                    .trim_start_matches(['*', '.'])
                    .trim_end_matches('.')
                    .to_string()
            })
            .collect();
        &normalized_owned
    } else {
        exts
    };

    let n = store.len();
    let limit = limit.min(n);
    let mut total_matched = 0usize;
    let mut top = TopK::new(spec, limit, n);

    if tokens.is_empty() {
        for idx in 0..n {
            if !pass_filters(store, idx, type_mask, exts) {
                continue;
            }
            total_matched += 1;
            top.push(store, idx, limit, spec.asc);
        }
        let chosen = top.into_sorted_indices();
        let hits = chosen
            .into_iter()
            .map(|idx| build_hit(store, idx, gen, Vec::new()))
            .collect();
        return QueryResult {
            hits,
            total_matched,
        };
    }

    let matchers: Vec<TokenMatcher<'_>> = tokens
        .iter()
        .map(|t| TokenMatcher::new(t.as_bytes()))
        .collect();

    if matchers.len() == 1 {
        let m0 = &matchers[0];
        for idx in 0..n {
            if !pass_filters(store, idx, type_mask, exts) {
                continue;
            }
            if m0.matches(store.name_lower(idx).as_bytes()) {
                total_matched += 1;
                top.push(store, idx, limit, spec.asc);
            }
        }
    } else {
        for idx in 0..n {
            if !pass_filters(store, idx, type_mask, exts) {
                continue;
            }
            let hay = store.name_lower(idx).as_bytes();
            if matchers.iter().all(|m| m.matches(hay)) {
                total_matched += 1;
                top.push(store, idx, limit, spec.asc);
            }
        }
    }

    let chosen = top.into_sorted_indices();
    if chosen.is_empty() {
        return QueryResult {
            hits: Vec::new(),
            total_matched,
        };
    }

    // 只对最终入选的 ≤ 200 条计算高亮区间。
    let finders: Vec<memmem::Finder<'_>> = tokens
        .iter()
        .map(|t| memmem::Finder::new(t.as_bytes()))
        .collect();

    let hits = chosen
        .into_iter()
        .map(|idx| {
            let lower = store.name_lower(idx);
            let haystack = lower.as_bytes();
            let mut ranges: Vec<MatchRange> = Vec::with_capacity(finders.len());
            for finder in &finders {
                let nlen = finder.needle().len();
                for pos in finder.find_iter(haystack) {
                    let (start, end) = byte_span_to_utf16(lower, pos, pos + nlen);
                    ranges.push(MatchRange { start, end });
                }
            }
            build_hit(store, idx, gen, merge_ranges(ranges))
        })
        .collect();

    QueryResult {
        hits,
        total_matched,
    }
}

#[inline]
fn build_hit(store: &IndexStore, idx: usize, gen: u64, ranges: Vec<MatchRange>) -> SearchHit {
    // 读顺序与 MetaCell::store 配对：先 Acquire 读 gen，再读 size/mtime。
    let meta = &store.metas[idx];
    let verified = meta.is_verified(gen);
    let failed = meta.is_failed(gen);
    let (size, mtime) = meta.load();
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
}
