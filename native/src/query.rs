use crate::file_kind::KIND_ALL;
use crate::model::{FileEntry, MatchRange, SearchHit};
use crate::text::{byte_offset_to_utf16, tokenize};
use memchr::memmem;
use std::cmp::Ordering;
use std::sync::Arc;

/// 统一的排序规则：修改时间倒序，同时间按文件名升序。
///
/// 关键点是**顺序不依赖索引里 Vec 的插入顺序**。索引现在支持原地 upsert 与
/// swap_remove，条目位置会变；如果结果顺序跟着位置走，同一个词搜两次就可能
/// 得到不同顺序。定成这条规则后，位置怎么变都不影响用户看到的结果。
fn by_recency(a: &usize, b: &usize, entries: &[Arc<FileEntry>]) -> Ordering {
    let ea = &entries[*a];
    let eb = &entries[*b];
    eb.mtime.cmp(&ea.mtime).then_with(|| ea.name.cmp(&eb.name))
}

/// 从候选下标里挑出最优先的 `limit` 个并按同一规则排好。
///
/// 用 `select_nth_unstable_by` 先做 O(n) 分区、再对前 limit 局部排序：
/// 10 万条命中时比整体排序快数倍，结果与整体排序一致。
fn pick_top(candidates: &mut Vec<usize>, limit: usize, entries: &[Arc<FileEntry>]) {
    if candidates.len() > limit {
        candidates.select_nth_unstable_by(limit, |a: &usize, b: &usize| by_recency(a, b, entries));
        candidates.truncate(limit);
    }
    candidates.sort_unstable_by(|a: &usize, b: &usize| by_recency(a, b, entries));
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

/// 空查询按修改时间倒序列出文件；否则空格分词按 AND 组合，
/// 类型位掩码前置过滤，按 `by_recency` 取前 limit 条。
pub fn search(
    entries: &[Arc<FileEntry>],
    query: &str,
    type_mask: u32,
    limit: usize,
) -> Vec<SearchHit> {
    if limit == 0 {
        return Vec::new();
    }
    let tokens = tokenize(query);

    if tokens.is_empty() {
        let mut list: Vec<usize> = (0..entries.len())
            .filter(|&i| type_mask == KIND_ALL || (entries[i].kind & type_mask) != 0)
            .collect();
        pick_top(&mut list, limit, entries);
        return list
            .into_iter()
            .map(|i| SearchHit {
                entry: Arc::clone(&entries[i]),
                ranges: Vec::new(),
            })
            .collect();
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

    pick_top(&mut matched, limit, entries);

    // 第二遍只对入选的这几百条构造高亮区间：每个 token 取所有出现位置，
    // 换算成 UTF-16 码元索引后合并重叠/相邻段。
    matched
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
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::file_kind::{KIND_ALL, KIND_DOCUMENT};

    fn entry(name: &str, mtime: i64) -> Arc<FileEntry> {
        Arc::new(FileEntry {
            name: name.to_string(),
            path: Arc::from(format!("/storage/Users/currentUser/Documents/{}", name)),
            name_lower: name.to_ascii_lowercase(),
            kind: KIND_DOCUMENT,
            size: 0,
            mtime,
        })
    }

    fn fixture() -> Vec<Arc<FileEntry>> {
        [
            "2025年度总结报告.docx",
            "2026年度鸿蒙架构方案设计.pdf",
            "鸿蒙文件搜索技术方案.pdf",
        ]
        .iter()
        .map(|n| entry(n, 0))
        .collect()
    }

    #[test]
    fn test_search_ranges_for_report_and_year() {
        let entries = fixture();
        for query in ["报告", "2025", "年度", "202"] {
            let hits = search(&entries, query, KIND_ALL, 50);
            assert!(!hits.is_empty(), "query '{}' should match", query);
            for hit in &hits {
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

    #[test]
    fn test_empty_query_sorts_by_mtime_desc() {
        let mut entries = fixture();
        Arc::get_mut(&mut entries[0]).unwrap().mtime = 100;
        Arc::get_mut(&mut entries[1]).unwrap().mtime = 300;
        Arc::get_mut(&mut entries[2]).unwrap().mtime = 200;
        let hits = search(&entries, "", KIND_ALL, 2);
        assert_eq!(hits.len(), 2);
        assert_eq!(hits[0].entry.name, "2026年度鸿蒙架构方案设计.pdf");
        assert_eq!(hits[1].entry.name, "鸿蒙文件搜索技术方案.pdf");
        assert!(hits.iter().all(|h| h.ranges.is_empty()));
    }

    /// 索引支持 swap_remove，条目位置会变。结果顺序必须与位置无关。
    #[test]
    fn order_is_independent_of_storage_position() {
        let forward: Vec<Arc<FileEntry>> = [("a.pdf", 100), ("b.pdf", 300), ("c.pdf", 200)]
            .iter()
            .map(|(n, m)| entry(n, *m))
            .collect();

        let mut reversed = forward.clone();
        reversed.reverse();

        let q1: Vec<String> = search(&forward, "pdf", KIND_ALL, 10)
            .into_iter()
            .map(|h| h.entry.name.to_string())
            .collect();
        let q2: Vec<String> = search(&reversed, "pdf", KIND_ALL, 10)
            .into_iter()
            .map(|h| h.entry.name.to_string())
            .collect();

        assert_eq!(q1, q2);
        assert_eq!(q1, vec!["b.pdf", "c.pdf", "a.pdf"]);
    }

    #[test]
    fn limit_returns_top_n_by_recency() {
        let entries: Vec<Arc<FileEntry>> = (0..1000)
            .map(|i| entry(&format!("file{}.pdf", i), i as i64))
            .collect();
        let hits = search(&entries, "pdf", KIND_ALL, 5);
        assert_eq!(hits.len(), 5);
        assert_eq!(hits[0].entry.name, "file999.pdf");
        assert_eq!(hits[4].entry.name, "file995.pdf");
        assert!(hits.iter().all(|h| h.ranges.len() == 1));
    }

    #[test]
    fn zero_limit_is_empty() {
        assert!(search(&fixture(), "pdf", KIND_ALL, 0).is_empty());
    }

    /// A6：同一个 token 出现多次时，每处都要高亮，而不是只画第一处。
    #[test]
    fn highlights_every_occurrence() {
        let entries = vec![entry("ab-ab-ab.pdf", 1)];
        let hits = search(&entries, "ab", KIND_ALL, 10);
        assert_eq!(hits.len(), 1);
        assert_eq!(
            hits[0]
                .ranges
                .iter()
                .map(|r| (r.start, r.end))
                .collect::<Vec<_>>(),
            vec![(0, 2), (3, 5), (6, 8)]
        );
    }

    /// A6：重叠区间必须合并成一段，否则 ArkTS 的 cursor 会吞掉后者。
    #[test]
    fn merges_overlapping_ranges() {
        let entries = vec![entry("abc.pdf", 1)];
        let hits = search(&entries, "ab bc", KIND_ALL, 10);
        assert_eq!(hits.len(), 1);
        assert_eq!(
            hits[0]
                .ranges
                .iter()
                .map(|r| (r.start, r.end))
                .collect::<Vec<_>>(),
            vec![(0, 3)]
        );
    }

    /// A6：重复 token 去重后只产生一份区间。
    #[test]
    fn duplicate_tokens_do_not_duplicate_ranges() {
        let entries = vec![entry("report.pdf", 1)];
        let hits = search(&entries, "pdf pdf", KIND_ALL, 10);
        assert_eq!(hits.len(), 1);
        assert_eq!(
            hits[0]
                .ranges
                .iter()
                .map(|r| (r.start, r.end))
                .collect::<Vec<_>>(),
            vec![(7, 10)]
        );
    }

    /// 非 ASCII 名字里的多次出现也要按 UTF-16 码元正确换算。
    #[test]
    fn utf16_ranges_for_repeated_cjk_token() {
        let entries = vec![entry("年度报告年度报告.pdf", 1)];
        let hits = search(&entries, "年度", KIND_ALL, 10);
        assert_eq!(hits.len(), 1);
        assert_eq!(
            hits[0]
                .ranges
                .iter()
                .map(|r| (r.start, r.end))
                .collect::<Vec<_>>(),
            vec![(0, 2), (4, 6)]
        );
    }
}
