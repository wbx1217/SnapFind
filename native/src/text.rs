/// 查询串分词：ASCII 小写化，保持字节长度不变，避免高亮偏移错位。
///
/// 重复的 token 只保留一份：`"pdf pdf"` 不该产出两段相同的高亮区间，
/// 也会让 AND 判断多做一次无意义的 memmem 查找。token 数量通常个位数，
/// 线性去重比建 HashSet 更省。
#[cfg(test)]
pub fn tokenize(query: &str) -> Vec<String> {
    let mut tokens: Vec<String> = Vec::new();
    for word in query.split_whitespace() {
        let token = word.to_ascii_lowercase();
        if !token.is_empty() && !tokens.contains(&token) {
            tokens.push(token);
        }
    }
    tokens
}

/// 把 UTF-8 字节偏移换算成 UTF-16 码元索引（JS String.slice 的索引单位）。
///
/// memmem 的匹配结果必然落在字符边界上；这里仍不直接切片，而是累计字符的
/// UTF-16 长度——万一将来有非边界输入，也只会得到「向下取整」的偏移，
/// 不会 panic 穿过 NAPI 的 extern "C" 边界。
#[cfg(test)]
pub fn byte_offset_to_utf16(s: &str, byte_offset: usize) -> usize {
    let boundary = byte_offset.min(s.len());
    if s.is_ascii() {
        return boundary;
    }
    let mut units: usize = 0;
    for (offset, ch) in s.char_indices() {
        // 只计入完整落在 boundary 之前的字符，等价于把偏移向下取整到字符边界。
        if offset + ch.len_utf8() > boundary {
            break;
        }
        units += ch.len_utf16();
    }
    units
}

/// 一次线性扫描同时把 `[start_byte, end_byte)` 转为 UTF-16 码元区间。
/// 纯 ASCII 文件名直接 O(1) 返回，零遍历。
#[inline]
pub fn byte_span_to_utf16(s: &str, start_byte: usize, end_byte: usize) -> (usize, usize) {
    let sb = start_byte.min(s.len());
    let eb = end_byte.min(s.len()).max(sb);
    if s.is_ascii() {
        return (sb, eb);
    }
    let mut units: usize = 0;
    let mut start_u16: Option<usize> = None;
    for (offset, ch) in s.char_indices() {
        // 与 byte_offset_to_utf16 对齐：非字符边界向下取整到当前字符起点。
        if start_u16.is_none() && offset + ch.len_utf8() > sb {
            start_u16 = Some(units);
        }
        if offset + ch.len_utf8() > eb {
            break;
        }
        units += ch.len_utf16();
    }
    let end_u16 = units;
    (start_u16.unwrap_or(end_u16).min(end_u16), end_u16)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_byte_to_utf16_offset() {
        let name = "2026年度鸿蒙架构方案设计.pdf";
        let lower = name.to_ascii_lowercase();
        let needle = "年度";
        let pos = lower
            .as_bytes()
            .windows(needle.len())
            .position(|w| w == needle.as_bytes())
            .unwrap();
        // 旧行为（字节偏移）：start=4, end=10 → JS slice(4,10) 会切出 "年度鸿蒙架构"
        assert_eq!(pos, 4);
        // 新行为（UTF-16 码元）：应为 start=4, end=6 → JS slice(4,6) 才是 "年度"
        let s = byte_offset_to_utf16(&lower, pos);
        let e = byte_offset_to_utf16(&lower, pos + needle.len());
        assert_eq!((s, e), (4, 6));
        assert_eq!(slice_utf16(name, s, e), "年度");
    }

    #[test]
    fn test_pure_chinese_prefix() {
        let name = "鸿蒙文件搜索技术方案.pdf";
        let needle = "文件";
        let pos = name
            .as_bytes()
            .windows(needle.len())
            .position(|w| w == needle.as_bytes())
            .unwrap();
        let s = byte_offset_to_utf16(name, pos);
        let e = byte_offset_to_utf16(name, pos + needle.len());
        assert_eq!((s, e), (2, 4));
        assert_eq!(slice_utf16(name, s, e), "文件");
    }

    #[test]
    fn byte_offset_beyond_len_is_clamped() {
        assert_eq!(byte_offset_to_utf16("abcd", 999), 4);
    }

    #[test]
    fn non_boundary_offset_does_not_panic() {
        // "年" 占 3 字节；byte_offset=1 落在字符中间，必须安全降级而不是 panic。
        assert_eq!(byte_offset_to_utf16("年度", 1), 0);
        assert_eq!(byte_offset_to_utf16("年度", 3), 1);
    }

    #[test]
    fn byte_span_matches_offset_semantics() {
        let name = "2026年度鸿蒙架构方案设计.pdf";
        assert_eq!(byte_span_to_utf16(name, 4, 10), (4, 6));
        assert_eq!(byte_span_to_utf16("年度", 1, 3), (0, 1));
        assert_eq!(byte_span_to_utf16("abcd", 3, 1), (3, 3));
        assert_eq!(byte_span_to_utf16("abcd", 1, 999), (1, 4));
    }

    #[test]
    fn tokenize_lowercases_and_dedupes() {
        assert_eq!(tokenize("PDF Report"), vec!["pdf", "report"]);
        assert_eq!(tokenize("pdf pdf  PDF"), vec!["pdf"]);
        assert!(tokenize("   ").is_empty());
    }

    fn slice_utf16(s: &str, start: usize, end: usize) -> String {
        let units: Vec<u16> = s.encode_utf16().skip(start).take(end - start).collect();
        String::from_utf16(&units).unwrap()
    }
}
