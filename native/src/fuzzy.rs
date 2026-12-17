//! Clean-room ASCII/UTF-8 subsequence fuzzy matcher for SnapFind ("Similar Results").

use crate::model::MatchRange;
use crate::text::byte_span_to_utf16;

/// 贪心定位子序列位置（`hay_chars` 来自小写名，保证大小写不敏感匹配）。
fn subsequence_positions(hay_chars: &[char], needle_chars: &[char]) -> Option<Vec<usize>> {
    let mut positions: Vec<usize> = Vec::with_capacity(needle_chars.len());
    let mut hi = 0usize;
    for &nc in needle_chars {
        let mut found = None;
        while hi < hay_chars.len() {
            if hay_chars[hi] == nc {
                found = Some(hi);
                hi += 1;
                break;
            }
            hi += 1;
        }
        positions.push(found?);
    }
    Some(positions)
}

/// 统一打分实现：连续命中、分隔符/词首、驼峰边界加权，间隙扣分。
/// 打分使用原始名（`orig_chars`）以保留驼峰边界加分；`positions` 是小写名中的字符下标。
fn score_positions(orig_chars: &[(usize, char)], positions: &[usize]) -> i32 {
    let mut score: i32 = 20;
    let mut prev_pos: Option<usize> = None;
    for &pos in positions {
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
    score
}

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
    let hay_only: Vec<char> = hay_chars.iter().map(|x| x.1).collect();
    let positions = subsequence_positions(&hay_only, &needle_chars)?;
    let score = score_positions(&orig_chars, &positions);

    let mut spans: Vec<(usize, usize)> = Vec::with_capacity(positions.len());
    for pos in positions {
        if let Some(&(sb, ch)) = orig_chars.get(pos) {
            spans.push((sb, sb + ch.len_utf8()));
        }
    }
    Some((score, spans))
}

/// 仅打分版本（不构造逐字符 span / UTF-16 区间），供 SimilarOnly 全量候选评分使用；
/// 分数与 [`fuzzy_subsequence_match`] / [`fuzzy_utf16_ranges`] 完全一致。
pub fn fuzzy_subsequence_score(
    name_orig: &str,
    name_lower: &str,
    needle_lower: &str,
) -> Option<i32> {
    if needle_lower.is_empty() {
        return Some(0);
    }
    let hay_chars: Vec<char> = name_lower.chars().collect();
    let orig_chars: Vec<(usize, char)> = name_orig.char_indices().collect();
    let needle_chars: Vec<char> = needle_lower.chars().collect();
    if needle_chars.len() > hay_chars.len() {
        return None;
    }
    let positions = subsequence_positions(&hay_chars, &needle_chars)?;
    Some(score_positions(&orig_chars, &positions))
}

/// 多词 SimilarOnly 评分：每个词都必须是子序列，返回各词分数之和。
pub fn fuzzy_score_only(name_orig: &str, name_lower: &str, tokens: &[String]) -> Option<i32> {
    let mut total_score = 0i32;
    for token in tokens {
        total_score += fuzzy_subsequence_score(name_orig, name_lower, token)?;
    }
    Some(total_score)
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
    fn camel_case_bonus_is_kept_and_score_only_matches_full_path() {
        let camel = "AnnualReport.pdf";
        let lower = "annualreport.pdf";
        let (camel_score, _) = fuzzy_subsequence_match(camel, lower, "rprt").unwrap();
        let (flat_score, _) = fuzzy_subsequence_match(lower, lower, "rprt").unwrap();
        assert_eq!(
            camel_score,
            flat_score + 8,
            "camel boundary on R in AnnualReport must add +8"
        );
        // score-only 与带 span 的版本分数严格一致（避免主线/Overlay 分差）。
        assert_eq!(
            fuzzy_subsequence_score(camel, lower, "rprt"),
            Some(camel_score)
        );
        let (ranges_score, _) =
            fuzzy_utf16_ranges(camel, lower, &["rprt".to_string()]).unwrap();
        assert_eq!(ranges_score, camel_score);
        assert_eq!(
            fuzzy_score_only(camel, lower, &["rprt".to_string()]),
            Some(camel_score)
        );
    }

    #[test]
    fn rejects_non_subsequence() {
        assert!(fuzzy_subsequence_match("report.pdf", "report.pdf", "rprz").is_none());
        assert!(fuzzy_subsequence_score("report.pdf", "report.pdf", "rprz").is_none());
    }
}
