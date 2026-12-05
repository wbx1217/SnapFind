use crate::file_kind::KIND_ALL;
use crate::model::{FileEntry, MatchRange, SearchHit};
use crate::text::{byte_offset_to_utf16, tokenize};
use memchr::memmem;
use std::cmp::Ordering;
use std::sync::Arc;

/// 排序字段。数值编码跨 NAPI 边界，比字符串省心（不用处理大小写/拼写）。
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

/// 排序规格。`asc` 与字段一起编码进比较器，避免比较器里反复取反。
#[derive(Clone, Copy, Debug)]
pub struct SortSpec {
    pub field: SortField,
    pub asc: bool,
}

impl SortSpec {
    pub fn new(field: SortField, asc: bool) -> Self {
        Self { field, asc }
    }

    /// 默认：名称升序。名称不依赖 stat，扫描期间也永远精确。
    ///
    /// 生产路径由 NAPI 的 `sort_field` 构造，这个便捷构造器只给测试用。
    #[cfg(test)]
    pub fn by_name_asc() -> Self {
        Self::new(SortField::Name, true)
    }
}

/// 排序键：一次比较所需的全部值在**排序之前**取好，比较过程完全不碰共享状态。
///
/// 为什么不能直接比较 `FileEntry`：`size`/`mtime` 存在 `MetaCell` 里，
/// 而元数据扫描（par=2）与视口水合会**并发** `store` 它们 —— 这是刻意的无锁设计。
/// 若比较器在排序中途读到不同值，`a<b && b<c && c<a` 可以同时成立，
/// `select_nth_unstable_by` / `sort_unstable_by` 的全序前提被破坏，
/// Rust 核心会在 `smallsort` 里直接 panic（已实测复现）。
///
/// 所以先把键固化成纯值（`&str` + `i128`），之后任何并发写入都不影响本次排序。
/// `i128` 是因为 size 是 u64、mtime 是 i64，转成同一宽度才能放进一个字段比。
#[derive(Clone, Copy)]
struct SortKey<'a> {
    /// 名称排序时用；数值排序时为 None。
    name: Option<&'a str>,
    /// 数值排序时用（size 或 mtime）；名称排序时无意义。
    num: i128,
    /// 最终 tie-breaker，恒升序。path 在结果集内唯一 ⇒ 保证是全序。
    path: &'a str,
    asc: bool,
}

impl<'a> SortKey<'a> {
    fn of(entry: &'a FileEntry, spec: SortSpec) -> Self {
        // 整个排序过程中唯一一次读原子量。
        let (size, mtime) = entry.meta.load();
        let (name, num) = match spec.field {
            SortField::Name => (Some(entry.name_lower.as_str()), 0i128),
            SortField::Mtime => (None, mtime as i128),
            SortField::Size => (None, size as i128),
        };
        Self {
            name,
            num,
            path: entry.path.as_ref(),
            asc: spec.asc,
        }
    }
}

impl Ord for SortKey<'_> {
    fn cmp(&self, other: &Self) -> Ordering {
        let primary = match (self.name, other.name) {
            (Some(a), Some(b)) => a.cmp(b),
            _ => self.num.cmp(&other.num),
        };
        let ordered = if self.asc { primary } else { primary.reverse() };
        // tie-breaker 不参与方向反转：否则同 size 的两条在升/降序下顺序不一致，
        // 且「取前 N」的结果会随 limit 漂移。path 唯一 ⇒ 全序成立。
        ordered.then_with(|| self.path.cmp(other.path))
    }
}

impl PartialOrd for SortKey<'_> {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl PartialEq for SortKey<'_> {
    fn eq(&self, other: &Self) -> bool {
        self.cmp(other) == Ordering::Equal
    }
}

impl Eq for SortKey<'_> {}

/// 从候选下标里挑出最优先的 `limit` 个并按同一规则排好。
///
/// 先把所有候选的排序键固化成 `SortKey`，再排序 —— 这样即使元数据在并发更新，
/// 本次排序用到的值也不会变，全序得以保证。
/// 复杂度仍是 O(n) 分区 + O(k log k) 局部排序，与原先一致。
fn pick_top(candidates: &mut Vec<usize>, limit: usize, entries: &[Arc<FileEntry>], spec: SortSpec) {
    // 关键：先把所有候选的排序键固化成 SortKey，再进行分区/排序。
    // 若在比较器里现读 MetaCell，元数据被并发改写时比较器就不再是全序，
    // sort_unstable_by 会在 core 的 smallsort 里 panic（见回归测试）。
    let mut keyed: Vec<(SortKey<'_>, usize)> = candidates
        .iter()
        .map(|&i| (SortKey::of(&entries[i], spec), i))
        .collect();

    if keyed.len() > limit {
        keyed.select_nth_unstable_by(limit, |a, b| a.0.cmp(&b.0));
        keyed.truncate(limit);
    }
    keyed.sort_unstable_by(|a, b| a.0.cmp(&b.0));

    candidates.clear();
    candidates.extend(keyed.into_iter().map(|(_, i)| i));
}

/// 合并重叠或相邻的高亮区间。
///
/// 多个 token 可能命中同一段字符（`"ab bc"` 于 `"abc"` → `[0,2)` 与 `[1,3)`），
/// 同一个 token 也可能出现多次。不合并的话 ArkTS 侧的 cursor 会吞掉后一段，
/// 表现为「明明匹配了却没高亮」。相邻区间合并后是连续的一段，渲染更自然。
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

/// 一次查询的结果：命中列表 + 未被 limit 截断的总数。
pub struct QueryResult {
    pub hits: Vec<SearchHit>,
    /// 命中总数（不受 limit 影响）。UI 用它显示「300 项（共 1247 项）」。
    pub total_matched: usize,
}

/// 空查询列出全部（按排序规格）；否则空格分词按 AND 组合，
/// 类型位掩码前置过滤，按 `spec` 取前 limit 条。
pub fn search(
    entries: &[Arc<FileEntry>],
    query: &str,
    type_mask: u32,
    limit: usize,
    spec: SortSpec,
) -> QueryResult {
    if limit == 0 {
        return QueryResult {
            hits: Vec::new(),
            total_matched: 0,
        };
    }
    let tokens = tokenize(query);

    if tokens.is_empty() {
        let mut list: Vec<usize> = (0..entries.len())
            .filter(|&i| type_mask == KIND_ALL || (entries[i].kind & type_mask) != 0)
            .collect();
        let total_matched = list.len();
        pick_top(&mut list, limit, entries, spec);
        return QueryResult {
            hits: list
                .into_iter()
                .map(|i| SearchHit {
                    entry: Arc::clone(&entries[i]),
                    ranges: Vec::new(),
                })
                .collect(),
            total_matched,
        };
    }

    let finders: Vec<memmem::Finder<'_>> = tokens
        .iter()
        .map(|t| memmem::Finder::new(t.as_bytes()))
        .collect();

    // 第一遍只判断「命中 / 不命中」，不构造 ranges。
    // 10 万条里命中可能有上万条，但最终只要前 limit 条；
    // 给每个命中都建一个 Vec<MatchRange> 是纯浪费（每个都是一次堆分配）。
    let mut matched: Vec<usize> = Vec::new();
    for (idx, entry) in entries.iter().enumerate() {
        if type_mask != KIND_ALL && (entry.kind & type_mask) == 0 {
            continue;
        }
        let haystack = entry.name_lower.as_bytes();
        if finders.iter().all(|f| f.find(haystack).is_some()) {
            matched.push(idx);
        }
    }

    let total_matched = matched.len();
    pick_top(&mut matched, limit, entries, spec);

    // 第二遍只对入选的这几百条构造高亮区间：每个 token 取所有出现位置，
    // 换算成 UTF-16 码元索引后合并重叠/相邻段。
    let hits = matched
        .into_iter()
        .map(|idx| {
            let entry = &entries[idx];
            let haystack = entry.name_lower.as_bytes();
            let mut ranges: Vec<MatchRange> = Vec::with_capacity(finders.len());
            for finder in &finders {
                // memmem 返回 UTF-8 字节偏移，ArkTS 的 slice 使用 UTF-16 码元索引。
                for pos in finder.find_iter(haystack) {
                    ranges.push(MatchRange {
                        start: byte_offset_to_utf16(&entry.name_lower, pos),
                        end: byte_offset_to_utf16(&entry.name_lower, pos + finder.needle().len()),
                    });
                }
            }
            SearchHit {
                entry: Arc::clone(&entries[idx]),
                ranges: merge_ranges(ranges),
            }
        })
        .collect();

    QueryResult {
        hits,
        total_matched,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::file_kind::{KIND_ALL, KIND_DOCUMENT};

    fn entry(name: &str, mtime: i64, size: u64) -> Arc<FileEntry> {
        let e = Arc::new(FileEntry::with_meta(
            name.to_string(),
            Arc::from(format!("/storage/Users/currentUser/Documents/{}", name)),
            name.to_ascii_lowercase(),
            KIND_DOCUMENT,
            size,
            mtime,
        ));
        e
    }

    fn fixture() -> Vec<Arc<FileEntry>> {
        [
            ("2025年度总结报告.docx", 100, 10),
            ("2026年度鸿蒙架构方案设计.pdf", 300, 30),
            ("鸿蒙文件搜索技术方案.pdf", 200, 20),
        ]
        .iter()
        .map(|(n, m, s)| entry(n, *m, *s))
        .collect()
    }

    fn names(r: &QueryResult) -> Vec<String> {
        r.hits.iter().map(|h| h.entry.name.clone()).collect()
    }

    #[test]
    fn default_name_sort_is_deterministic() {
        let entries = fixture();
        let r = search(&entries, "", KIND_ALL, 10, SortSpec::by_name_asc());
        assert_eq!(r.total_matched, 3);
        // name_lower 升序：数字开头 < 中文
        let mut expected = names(&r);
        expected.sort_by_key(|s: &String| s.to_ascii_lowercase());
        assert_eq!(names(&r), expected);
    }

    #[test]
    fn sort_by_mtime_desc() {
        let entries = fixture();
        let r = search(
            &entries,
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
        let entries = fixture();
        let r = search(
            &entries,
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

    /// 同名不同目录时，比较器必须仍能定序（path 作 tie-breaker）。
    #[test]
    fn name_ties_are_broken_by_path() {
        let entries = vec![
            Arc::new(FileEntry::with_meta(
                "same.txt".to_string(),
                Arc::from("/b/same.txt"),
                "same.txt".to_string(),
                KIND_DOCUMENT,
                1,
                1,
            )),
            Arc::new(FileEntry::with_meta(
                "same.txt".to_string(),
                Arc::from("/a/same.txt"),
                "same.txt".to_string(),
                KIND_DOCUMENT,
                1,
                1,
            )),
        ];
        let r = search(&entries, "", KIND_ALL, 10, SortSpec::by_name_asc());
        let paths: Vec<&str> = r.hits.iter().map(|h| h.entry.path.as_ref()).collect();
        assert_eq!(
            paths,
            vec!["/a/same.txt", "/b/same.txt"],
            "同 name 按 path 定序"
        );
    }

    /// total_matched 不受 limit 截断，供 UI 显示「已有更多」。
    #[test]
    fn total_matched_ignores_limit() {
        let entries = fixture();
        let r = search(&entries, "", KIND_ALL, 1, SortSpec::by_name_asc());
        assert_eq!(r.hits.len(), 1);
        assert_eq!(r.total_matched, 3);
    }

    #[test]
    fn test_search_ranges_for_report_and_year() {
        let entries = fixture();
        for query in ["报告", "2025", "年度", "202"] {
            let r = search(&entries, query, KIND_ALL, 50, SortSpec::by_name_asc());
            assert!(!r.hits.is_empty(), "query '{}' should match", query);
            for hit in &r.hits {
                for range in &hit.ranges {
                    let units: Vec<u16> = hit
                        .entry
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

    /// 索引支持 swap_remove，条目位置会变。结果顺序必须与位置无关。
    #[test]
    fn order_is_independent_of_storage_position() {
        let forward: Vec<Arc<FileEntry>> =
            [("a.pdf", 100, 1), ("b.pdf", 300, 2), ("c.pdf", 200, 3)]
                .iter()
                .map(|(n, m, s)| entry(n, *m, *s))
                .collect();
        let mut reversed = forward.clone();
        reversed.reverse();

        let spec = SortSpec::new(SortField::Mtime, false);
        let q1 = names(&search(&forward, "pdf", KIND_ALL, 10, spec));
        let q2 = names(&search(&reversed, "pdf", KIND_ALL, 10, spec));
        assert_eq!(q1, q2);
        assert_eq!(q1, vec!["b.pdf", "c.pdf", "a.pdf"]);
    }

    #[test]
    fn limit_returns_top_n_by_mtime() {
        let entries: Vec<Arc<FileEntry>> = (0..1000)
            .map(|i| entry(&format!("file{}.pdf", i), i as i64, i as u64))
            .collect();
        let r = search(
            &entries,
            "pdf",
            KIND_ALL,
            5,
            SortSpec::new(SortField::Mtime, false),
        );
        assert_eq!(r.hits.len(), 5);
        assert_eq!(r.hits[0].entry.name, "file999.pdf");
        assert_eq!(r.hits[4].entry.name, "file995.pdf");
        assert_eq!(r.total_matched, 1000);
    }

    #[test]
    fn zero_limit_is_empty() {
        let r = search(&fixture(), "pdf", KIND_ALL, 0, SortSpec::by_name_asc());
        assert!(r.hits.is_empty());
        assert_eq!(r.total_matched, 0);
    }

    #[test]
    fn highlights_every_occurrence() {
        let entries = vec![entry("ab-ab-ab.pdf", 1, 1)];
        let r = search(&entries, "ab", KIND_ALL, 10, SortSpec::by_name_asc());
        assert_eq!(
            r.hits[0]
                .ranges
                .iter()
                .map(|x| (x.start, x.end))
                .collect::<Vec<_>>(),
            vec![(0, 2), (3, 5), (6, 8)]
        );
    }

    #[test]
    fn merges_overlapping_ranges() {
        let entries = vec![entry("abc.pdf", 1, 1)];
        let r = search(&entries, "ab bc", KIND_ALL, 10, SortSpec::by_name_asc());
        assert_eq!(
            r.hits[0]
                .ranges
                .iter()
                .map(|x| (x.start, x.end))
                .collect::<Vec<_>>(),
            vec![(0, 3)]
        );
    }

    #[test]
    fn duplicate_tokens_do_not_duplicate_ranges() {
        let entries = vec![entry("report.pdf", 1, 1)];
        let r = search(&entries, "pdf pdf", KIND_ALL, 10, SortSpec::by_name_asc());
        assert_eq!(
            r.hits[0]
                .ranges
                .iter()
                .map(|x| (x.start, x.end))
                .collect::<Vec<_>>(),
            vec![(7, 10)]
        );
    }

    #[test]
    fn utf16_ranges_for_repeated_cjk_token() {
        let entries = vec![entry("年度报告年度报告.pdf", 1, 1)];
        let r = search(&entries, "年度", KIND_ALL, 10, SortSpec::by_name_asc());
        assert_eq!(
            r.hits[0]
                .ranges
                .iter()
                .map(|x| (x.start, x.end))
                .collect::<Vec<_>>(),
            vec![(0, 2), (4, 6)]
        );
    }

    #[test]
    fn filters_by_type_mask() {
        let mut entries = fixture();
        // 把一个改成图片类型，掩码过滤后应只剩 2 条
        Arc::get_mut(&mut entries[0]).unwrap().kind = crate::file_kind::KIND_IMAGE;
        let r = search(&entries, "", KIND_DOCUMENT, 10, SortSpec::by_name_asc());
        assert_eq!(r.total_matched, 2);
        assert!(r.hits.iter().all(|h| h.entry.kind == KIND_DOCUMENT));
    }

    /// 回归：元数据被并发改写时，排序键必须先固化，否则比较器不再是全序，
    /// `sort_unstable_by` 会在 core 的 smallsort 里 panic。
    ///
    /// 这个测试用「边排序边改 size」来逼近真实场景（后台元数据扫描 par=2 +
    /// 视口水合），若排序键没有固化，会以很短的间隔反复触发 panic。
    #[test]
    fn sort_is_stable_under_concurrent_meta_writes() {
        use std::sync::atomic::{AtomicBool, Ordering};
        use std::sync::Arc as StdArc;

        let entries: Vec<Arc<FileEntry>> = (0..20000)
            .map(|i| entry(&format!("f{:04}.pdf", i), i as i64, i as u64))
            .collect();
        let stop = StdArc::new(AtomicBool::new(false));

        // 后台线程不停改 size，模拟元数据阶段与视口水合的并发写入。
        let writer = {
            let entries = entries.clone();
            let stop = StdArc::clone(&stop);
            std::thread::spawn(move || {
                let mut round = 0u64;
                // 每轮把所有条目的 size 全部改一遍：让「同一批候选在排序中途
                // 读到不同值」的概率足够高，否则测试会假阴性。
                while !stop.load(Ordering::Relaxed) {
                    for e in entries.iter() {
                        e.meta.store(round % 1000, round as i64, 1);
                    }
                    round = round.wrapping_add(1);
                }
            })
        };

        // 反复按 size 排序：全序被破坏时这里会 panic。
        for _ in 0..200 {
            let r = search(
                &entries,
                "pdf",
                KIND_ALL,
                20000,
                SortSpec::new(SortField::Size, false),
            );
            assert!(!r.hits.is_empty());
        }
        stop.store(true, Ordering::Relaxed);
        writer.join().unwrap();
    }

    /// 排序结果必须与「先完整排序再取前 N」一致，不受 limit 影响。
    #[test]
    fn top_n_matches_full_sort() {
        let entries: Vec<Arc<FileEntry>> = (0..500)
            .map(|i| entry(&format!("x{:03}.pdf", i), 0, (i * 37 % 500) as u64))
            .collect();
        let spec = SortSpec::new(SortField::Size, false);

        let top5 = search(&entries, "pdf", KIND_ALL, 5, spec);
        let all = search(&entries, "pdf", KIND_ALL, 500, spec);
        let top_names: Vec<&str> = top5.hits.iter().map(|h| h.entry.name.as_str()).collect();
        let expect: Vec<&str> = all.hits[..5]
            .iter()
            .map(|h| h.entry.name.as_str())
            .collect();
        assert_eq!(top_names, expect, "取前 N 必须等于完整排序的前 N");
    }
}
