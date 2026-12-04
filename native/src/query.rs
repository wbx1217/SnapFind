use crate::file_kind::KIND_ALL;
use crate::model::{FileEntry, MatchRange, SearchHit};
use crate::text::{byte_offset_to_utf16, tokenize};
use memchr::memmem;

/// 空查询按修改时间倒序列出文件；否则空格分词按 AND 组合，
/// 类型位掩码前置过滤，按扫描顺序返回前 limit 条。
pub fn search(entries: &[FileEntry], query: &str, type_mask: u32, limit: usize) -> Vec<SearchHit> {
    let tokens = tokenize(query);

    if tokens.is_empty() {
        let mut list: Vec<&FileEntry> = entries
            .iter()
            .filter(|e| type_mask == KIND_ALL || (e.kind & type_mask) != 0)
            .collect();
        list.sort_unstable_by(|a, b| b.mtime.cmp(&a.mtime).then_with(|| a.name.cmp(&b.name)));
        return list
            .into_iter()
            .take(limit)
            .map(|e| SearchHit {
                entry: e.clone(),
                ranges: Vec::new(),
            })
            .collect();
    }

    let finders: Vec<memmem::Finder<'_>> = tokens
        .iter()
        .map(|t| memmem::Finder::new(t.as_bytes()))
        .collect();

    let mut hits = Vec::with_capacity(limit.min(512));
    for entry in entries {
        if type_mask != KIND_ALL && (entry.kind & type_mask) == 0 {
            continue;
        }

        let haystack = entry.name_lower.as_bytes();
        if !finders.iter().all(|finder| finder.find(haystack).is_some()) {
            continue;
        }

        // memmem 返回 UTF-8 字节偏移，ArkTS 的 slice 使用 UTF-16 码元索引。
        let mut ranges: Vec<MatchRange> = Vec::with_capacity(finders.len());
        for finder in &finders {
            if let Some(pos) = finder.find(haystack) {
                ranges.push(MatchRange {
                    start: byte_offset_to_utf16(&entry.name_lower, pos),
                    end: byte_offset_to_utf16(&entry.name_lower, pos + finder.needle().len()),
                });
            }
        }
        ranges.sort_by_key(|r| r.start);
        hits.push(SearchHit {
            entry: entry.clone(),
            ranges,
        });

        if hits.len() >= limit {
            break;
        }
    }

    hits
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::file_kind::{KIND_ALL, KIND_DOCUMENT};

    fn fixture() -> Vec<FileEntry> {
        ["2025年度总结报告.docx", "2026年度鸿蒙架构方案设计.pdf", "鸿蒙文件搜索技术方案.pdf"]
            .iter()
            .map(|n| FileEntry {
                name: n.to_string(),
                path: format!("/storage/Users/currentUser/Documents/{}", n),
                name_lower: n.to_ascii_lowercase(),
                kind: KIND_DOCUMENT,
                size: 0,
                mtime: 0,
            })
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
        entries[0].mtime = 100;
        entries[1].mtime = 300;
        entries[2].mtime = 200;
        let hits = search(&entries, "", KIND_ALL, 2);
        assert_eq!(hits.len(), 2);
        assert_eq!(hits[0].entry.name, "2026年度鸿蒙架构方案设计.pdf");
        assert_eq!(hits[1].entry.name, "鸿蒙文件搜索技术方案.pdf");
        assert!(hits.iter().all(|h| h.ranges.is_empty()));
    }
}
