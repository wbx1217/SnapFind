//! Clean-room relevance ranking for SnapFind.
//!
//! Strict hierarchy:
//!   1. `MatchClass` (Exact > Prefix > Contains > PinyinExactOrPrefix > PinyinContains > Fuzzy)
//!   2. `score` (base match quality + frecency bonus + path bonus - depth penalty)
//!   3. Shorter path length, then deterministic path order

use rustc_hash::FxHashMap;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum MatchClass {
    Fuzzy = 0,
    PinyinContains = 1,
    PinyinExactOrPrefix = 2,
    Contains = 3,
    Prefix = 4,
    Exact = 5,
}

pub const MAX_FRECENCY_BONUS: i32 = 64;
const FRECENCY_SCALE: f64 = 24.0;
pub const HOME_BONUS: i32 = 8;
const FREE_DEPTH: usize = 5;
pub const MAX_DEPTH_PENALTY: i32 = 8;

#[inline]
pub fn frecency_bonus(decayed_weight: f64) -> i32 {
    if !decayed_weight.is_finite() || decayed_weight <= 0.0 {
        return 0;
    }
    let raw = (FRECENCY_SCALE * decayed_weight.ln_1p()).round() as i32;
    raw.clamp(0, MAX_FRECENCY_BONUS)
}

#[inline]
pub fn path_bonus(dir_path: &str) -> i32 {
    let mut bonus = 0i32;
    if is_primary_user_dir(dir_path) {
        bonus += HOME_BONUS;
    }
    let depth = dir_path
        .bytes()
        .filter(|&b| b == b'/' || b == b'\\')
        .count();
    let extra = i32::try_from(depth.saturating_sub(FREE_DEPTH)).unwrap_or(i32::MAX);
    bonus -= extra.min(MAX_DEPTH_PENALTY);
    bonus
}

#[inline]
fn is_primary_user_dir(dir_path: &str) -> bool {
    for seg in dir_path.split(['/', '\\']) {
        if seg.eq_ignore_ascii_case("desktop")
            || seg.eq_ignore_ascii_case("documents")
            || seg.eq_ignore_ascii_case("download")
            || seg.eq_ignore_ascii_case("downloads")
        {
            return true;
        }
    }
    false
}

/// 评估主通道（字面 + 拼音）的 `MatchClass` 与基础分。
///
/// 约定：
/// - `all_literal == true` 时，`MatchClass` 必在 `Contains..=Exact`；
/// - 只要任一词走了拼音，降为 `PinyinExactOrPrefix` 或 `PinyinContains`，且基础分按 0.75 折算。
pub fn classify_primary(
    name_lower: &str,
    tokens: &[String],
    all_literal: bool,
    pinyin_prefix_or_exact: bool,
) -> (MatchClass, i32) {
    if tokens.is_empty() {
        return (MatchClass::Contains, 0);
    }

    if !all_literal {
        let class = if pinyin_prefix_or_exact {
            MatchClass::PinyinExactOrPrefix
        } else {
            MatchClass::PinyinContains
        };
        // 拼音基础分按 0.75 折算，确保同长度英文文件排在前面。
        let base = if pinyin_prefix_or_exact { 45 } else { 24 };
        return (class, base);
    }

    let stem = match name_lower.rsplit_once('.') {
        Some((s, _)) if !s.is_empty() => s,
        _ => name_lower,
    };

    if tokens.len() == 1 {
        let t = tokens[0].as_str();
        if name_lower == t || stem == t {
            return (MatchClass::Exact, 100);
        }
        if name_lower.starts_with(t) {
            return (MatchClass::Prefix, 80);
        }
        return (MatchClass::Contains, 40);
    }

    // 多词：若完整空格拼接等于全名或 stem -> Exact；若首词是前缀 -> Prefix；否则 Contains。
    let total_token_bytes: usize = tokens.iter().map(String::len).sum();
    let expected_joined_len = total_token_bytes + tokens.len() - 1;
    let is_exact_multi = (name_lower.len() == expected_joined_len
        || stem.len() == expected_joined_len)
        && tokens_join_eq(name_lower, stem, tokens);

    if is_exact_multi {
        (MatchClass::Exact, 100)
    } else if name_lower.starts_with(tokens[0].as_str()) {
        (MatchClass::Prefix, 80)
    } else {
        (MatchClass::Contains, 40)
    }
}

fn tokens_join_eq(name_lower: &str, stem: &str, tokens: &[String]) -> bool {
    let joined = tokens.join(" ");
    name_lower == joined || stem == joined
}

/// 供 `Search` 使用的轻量上下文，在单次查询期间只读。
pub struct RankContext {
    pub frecency: FxHashMap<String, f64>,
}

impl RankContext {
    pub fn empty() -> Self {
        Self {
            frecency: FxHashMap::default(),
        }
    }

    #[inline]
    pub fn frecency_bonus_for(&self, full_path: &str) -> i32 {
        if self.frecency.is_empty() {
            return 0;
        }
        self.frecency
            .get(full_path)
            .map_or(0, |&w| frecency_bonus(w))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn match_class_strict_hierarchy_beats_frecency() {
        let exact = (MatchClass::Exact, 100 + frecency_bonus(0.0));
        let prefix_high_freq = (MatchClass::Prefix, 80 + frecency_bonus(1000.0));
        let contains_high_freq = (MatchClass::Contains, 40 + frecency_bonus(1000.0));
        let pinyin_prefix = (MatchClass::PinyinExactOrPrefix, 45 + frecency_bonus(1000.0));
        let pinyin_contains = (MatchClass::PinyinContains, 24 + frecency_bonus(1000.0));

        assert!(exact > prefix_high_freq);
        assert!(prefix_high_freq > contains_high_freq);
        assert!(contains_high_freq > pinyin_prefix);
        assert!(pinyin_prefix > pinyin_contains);
    }

    #[test]
    fn path_bonus_prefers_user_dirs_and_penalizes_deep_paths() {
        assert!(path_bonus("/storage/Users/currentUser/Desktop") > 0);
        assert!(path_bonus("/a/b/c/d/e/f/g/h/i/j") < 0);
    }
}
