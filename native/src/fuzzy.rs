//! Clean-room ASCII/UTF-8 subsequence fuzzy matcher for SnapFind ("Similar Results").

use crate::model::MatchRange;
use crate::text::byte_span_to_utf16;

/// 跳字子序列匹配并打分：
/// - 连续字符命中加权
/// - 词首 / 分隔符后命中加权
/// - 驼峰边界加权
/// - 间隙距离扣分
///
/// 返回 `Some((score, matched_byte_spans))`；未命中返回 `None`。
pub fn fuzzy_subsequence_match(
    name_orig: &str,
    name_lower: &str,
    needle_lower: &str,
) -> Option<(i32, Vec<(usize, usize)>)> {
    if needle_lower.is_empty() {
        return Some((0, Vec::new()));
    }
    let hay_chars: Vec<(usize, char)> = name_lower.char_indices().collect();
    let orig_chars: Vec<(usize, char)> = name_orig.char_indices().collect();
    let needle_chars: Vec<char> = needle_lower.chars().collect();
    if needle_chars.len() > hay_chars.len() {
        return None;
    }

    // 贪心前置匹配定位；同时确认存在子序列。
    let mut positions: Vec<usize> = Vec::with_capacity(needle_chars.len());
    let mut hi = 0usize;
    for &nc in &needle_chars {
        let mut found = None;
        while hi < hay_chars.len() {
            if hay_chars[hi].1 == nc {
                found = Some(hi);
                hi += 1;
                break;
            }
            hi += 1;
        }
        positions.push(found?);
    }

    let mut score: i32 = 20;
    let mut prev_pos: Option<usize> = None;
    for &pos in &positions {
        if pos == 0 {
            score += 12;
        } else {
            let prev_ch = orig_chars.get(pos - 1).map(|x| x.1).unwrap_or('\0');
            let cur_ch = orig_chars.get(pos).map(|x| x.1).unwrap_or('\0');
            if matches!(prev_ch, '/' | '\\' | '_' | '-' | '.' | ' ') {
                score += 10;
            } else if prev_ch.is_ascii_lowercase() && cur_ch.is_ascii_uppercase() {
                score += 8;
            }
        }
        if let Some(p) = prev_pos {
            if pos == p + 1 {
                score += 12;
            } else {
                let gap = (pos - p - 1) as i32;
                score -= gap.min(8);
            }
        }
        prev_pos = Some(pos);
    }

    let mut spans: Vec<(usize, usize)> = Vec::with_capacity(positions.len());
    for pos in positions {
        if let Some(&(sb, ch)) = orig_chars.get(pos) {
            spans.push((sb, sb + ch.len_utf8()));
        }
    }
    Some((score, spans))
}

pub fn fuzzy_utf16_ranges(
    name_orig: &str,
    name_lower: &str,
    tokens: &[String],
) -> Option<(i32, Vec<MatchRange>)> {
    let mut total_score = 0i32;
    let mut ranges = Vec::new();
    for token in tokens {
        let (sc, spans) = fuzzy_subsequence_match(name_orig, name_lower, token)?;
        total_score += sc;
        for (sb, eb) in spans {
            let (start, end) = byte_span_to_utf16(name_orig, sb, eb);
            ranges.push(MatchRange { start, end });
        }
    }
    Some((total_score, ranges))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matches_subsequence_with_boundary_bonus() {
        let (score1, spans) =
            fuzzy_subsequence_match("AnnualReport.pdf", "annualreport.pdf", "rprt").unwrap();
        assert!(!spans.is_empty());
        let (score2, _) =
            fuzzy_subsequence_match("xrxpxrxt.pdf", "xrxpxrxt.pdf", "rprt").unwrap();
        assert!(score1 > score2, "boundary/compact match should score higher");
    }

    #[test]
    fn rejects_non_subsequence() {
        assert!(fuzzy_subsequence_match("report.pdf", "report.pdf", "rprz").is_none());
    }
}
