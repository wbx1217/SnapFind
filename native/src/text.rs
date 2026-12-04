/// 查询串分词：ASCII 小写化，保持字节长度不变，避免高亮偏移错位。
pub fn tokenize(query: &str) -> Vec<String> {
    query
        .split_whitespace()
        .map(|s| s.to_ascii_lowercase())
        .filter(|s| !s.is_empty())
        .collect()
}

/// 把 UTF-8 字节偏移换算成 UTF-16 码元索引（JS String.slice 的索引单位）。
/// byte_offset 必须落在 UTF-8 字符边界上（memmem 的匹配结果满足此条件）。
pub fn byte_offset_to_utf16(s: &str, byte_offset: usize) -> usize {
    let boundary = byte_offset.min(s.len());
    s[..boundary].encode_utf16().count()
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
        assert_eq!(slice_utf16(&name, s, e), "年度");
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

    fn slice_utf16(s: &str, start: usize, end: usize) -> String {
        let units: Vec<u16> = s.encode_utf16().skip(start).take(end - start).collect();
        String::from_utf16(&units).unwrap()
    }
}
