//! Clean-room Chinese Pinyin module for SnapFind.
//!
//! Data source: `native/data/pinyin.txt` (generated from Unicode CLDR Han-Latin)
//! and `native/data/pinyin-poly.txt` (common polyphonic characters).
//!
//! Match and highlight share one spelling generator ([`spellings_owned`]): every
//! reading combination (primary + every alternative reading index, up to
//! [`MAX_READING_COMBOS`]) emits a full-pinyin spelling and an initials spelling,
//! each carrying a byte-offset syllable-boundary bitmap. Both matching and
//! highlighting require a match to *start* on a syllable boundary, so `hang` no
//! longer matches inside `chang` (长沙) and `an` no longer matches inside `xiang`
//! (项目). Initials spellings have a boundary at every character, preserving
//! initials-substring behaviour (`bg`, `xm`, ...); ASCII characters keep a
//! boundary per byte, preserving ordinary substring behaviour for ASCII text.

use memchr::memmem;
use std::sync::OnceLock;

const FIRST_HAN: u32 = 0x4E00;
const LAST_HAN: u32 = 0x9FFF;
const IN_POLY: u16 = 0x8000;
/// Upper bound on generated reading combinations (primary + single-character
/// alternatives). Bounds pathological memory for names with many polyphonic
/// characters while covering every alternative reading in normal filenames.
pub const MAX_READING_COMBOS: usize = 16;

const RAW_PRIMARY: &str = include_str!("../data/pinyin.txt");
const RAW_POLY: &str = include_str!("../data/pinyin-poly.txt");

struct PinyinTable {
    syllables: Vec<&'static str>,
    primary: Vec<u16>,
    poly: Vec<(char, Vec<&'static str>)>,
}

static TABLE: OnceLock<PinyinTable> = OnceLock::new();

fn table() -> &'static PinyinTable {
    TABLE.get_or_init(PinyinTable::build)
}

impl PinyinTable {
    fn build() -> Self {
        let mut primary = vec![0u16; (LAST_HAN - FIRST_HAN + 1) as usize];
        let mut syllables = Vec::with_capacity(420);

        for line in RAW_PRIMARY
            .lines()
            .filter(|l| !l.is_empty() && !l.starts_with('#'))
        {
            let Some((syl, chars)) = line.split_once(' ') else {
                continue;
            };
            syllables.push(syl);
            let Ok(idx) = u16::try_from(syllables.len()) else {
                break;
            };
            for ch in chars.chars() {
                if let Some(slot) = han_slot(ch) {
                    primary[slot] = idx;
                }
            }
        }

        let mut poly = Vec::new();
        for line in RAW_POLY
            .lines()
            .filter(|l| !l.is_empty() && !l.starts_with('#'))
        {
            let mut parts = line.split_whitespace();
            let Some(ch) = parts.next().and_then(|w| w.chars().next()) else {
                continue;
            };
            let readings: Vec<&'static str> = parts.collect();
            if readings.is_empty() {
                continue;
            }
            if let Some(slot) = han_slot(ch) {
                primary[slot] |= IN_POLY;
                poly.push((ch, readings));
            }
        }
        poly.sort_unstable_by_key(|(c, _)| *c);

        Self {
            syllables,
            primary,
            poly,
        }
    }

    fn readings(&self, ch: char) -> &[&'static str] {
        let Some(slot) = han_slot(ch) else {
            return &[];
        };
        let code = self.primary[slot];
        if code & IN_POLY != 0 {
            if let Ok(pos) = self.poly.binary_search_by_key(&ch, |(c, _)| *c) {
                return &self.poly[pos].1;
            }
        }
        let idx = (code & !IN_POLY) as usize;
        if idx == 0 {
            &[]
        } else {
            self.syllables
                .get(idx - 1)
                .map_or(&[], std::slice::from_ref)
        }
    }
}

#[inline]
fn han_slot(ch: char) -> Option<usize> {
    let cp = u32::from(ch);
    if (FIRST_HAN..=LAST_HAN).contains(&cp) {
        Some((cp - FIRST_HAN) as usize)
    } else {
        None
    }
}

#[inline]
pub fn has_han(s: &str) -> bool {
    !s.is_ascii() && s.chars().any(|c| han_slot(c).is_some())
}

/// 一个拼写及其音节边界位图（第 `i` 位为 1 表示字节偏移 `i` 是音节/字符起点）。
#[derive(Clone, Copy, Debug)]
pub struct SpellingRef<'a> {
    pub text: &'a str,
    pub boundaries: &'a [u8],
}

impl SpellingRef<'_> {
    /// 字节偏移 `byte_off` 是否为音节起点。位图缺位按“非边界”处理（安全保守）。
    #[inline]
    pub fn is_boundary(&self, byte_off: usize) -> bool {
        bitmap_is_boundary(self.boundaries, byte_off)
    }
}

#[inline]
fn bitmap_is_boundary(boundaries: &[u8], byte_off: usize) -> bool {
    boundaries
        .get(byte_off >> 3)
        .is_some_and(|b| (b & (1u8 << (byte_off & 7))) != 0)
}

/// 堆上持有的一组拼写（供 Overlay / 测试等非 mmap 路径使用）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OwnedSpelling {
    pub text: String,
    pub boundaries: Vec<u8>,
}

impl OwnedSpelling {
    #[inline]
    pub fn as_ref(&self) -> SpellingRef<'_> {
        SpellingRef {
            text: &self.text,
            boundaries: &self.boundaries,
        }
    }
}

/// 覆盖 `text.len() + 1` 个字节偏移（`0..=len`）所需的位图字节数。
#[inline]
pub fn boundary_bitmap_len(text_len: usize) -> usize {
    (text_len + 8) / 8
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum SpellingMode {
    Full,
    Initials,
}

/// 由原始名（按字符带字节区间）生成一组读音组合：首选 + 每个多音字位置的
/// **全部**备选读音（`alt_idx = 1..readings.len()`），最多 `MAX_READING_COMBOS` 组。
fn reading_combos(char_readings: &[&[&'static str]]) -> Vec<Vec<usize>> {
    let base = vec![0usize; char_readings.len()];
    let mut combos = Vec::with_capacity(4);
    combos.push(base.clone());
    'outer: for (pos, readings) in char_readings.iter().enumerate() {
        for alt_idx in 1..readings.len() {
            let mut alt = base.clone();
            alt[pos] = alt_idx;
            combos.push(alt);
            if combos.len() >= MAX_READING_COMBOS {
                break 'outer;
            }
        }
    }
    combos
}

struct BuiltSpelling {
    text: String,
    boundaries: Vec<u8>,
    /// 每个拼写字节对应的原名字符下标（用于把命中片段反查回原文字符）。
    origin: Vec<usize>,
}

#[inline]
fn set_boundary(bits: &mut Vec<u8>, off: usize) {
    let byte = off >> 3;
    if bits.len() <= byte {
        bits.resize(byte + 1, 0);
    }
    bits[byte] |= 1u8 << (off & 7);
}

fn build_spelling(
    chars: &[(usize, usize, char)],
    char_readings: &[&[&'static str]],
    combo: &[usize],
    mode: SpellingMode,
) -> BuiltSpelling {
    let mut text = String::with_capacity(chars.len() * 6);
    let mut boundaries: Vec<u8> = Vec::with_capacity(chars.len());
    let mut origin: Vec<usize> = Vec::with_capacity(chars.len() * 6);
    for (i, &(_, _, ch)) in chars.iter().enumerate() {
        // 每个原名字符的起始位置都是一个音节/字符边界。
        set_boundary(&mut boundaries, text.len());
        let readings = char_readings[i];
        if readings.is_empty() {
            let lc = ch.to_ascii_lowercase();
            text.push(lc);
            for _ in 0..lc.len_utf8() {
                origin.push(i);
            }
        } else {
            let idx = combo.get(i).copied().unwrap_or(0).min(readings.len() - 1);
            let syl = readings[idx];
            match mode {
                SpellingMode::Full => {
                    text.push_str(syl);
                    for _ in 0..syl.len() {
                        origin.push(i);
                    }
                }
                SpellingMode::Initials => {
                    if let Some(first) = syl.bytes().next() {
                        text.push(first as char);
                        origin.push(i);
                    }
                }
            }
        }
    }
    set_boundary(&mut boundaries, text.len());
    boundaries.resize(boundary_bitmap_len(text.len()), 0);
    BuiltSpelling {
        text,
        boundaries,
        origin,
    }
}

fn build_all_spellings(name: &str) -> Vec<BuiltSpelling> {
    if !has_han(name) {
        return Vec::new();
    }
    let tbl = table();
    let chars: Vec<(usize, usize, char)> = name
        .char_indices()
        .map(|(start, ch)| (start, start + ch.len_utf8(), ch))
        .collect();
    let char_readings: Vec<&[&'static str]> =
        chars.iter().map(|&(_, _, ch)| tbl.readings(ch)).collect();
    let combos = reading_combos(&char_readings);

    let mut out: Vec<BuiltSpelling> = Vec::with_capacity(combos.len() * 2);
    for combo in &combos {
        for mode in [SpellingMode::Full, SpellingMode::Initials] {
            let built = build_spelling(&chars, &char_readings, combo, mode);
            if built.text.is_empty() || out.iter().any(|s| s.text == built.text) {
                continue;
            }
            out.push(built);
        }
    }
    out
}

/// 生成全部拼音拼写（仅文本，兼容测试/调试）。每个读音组合依次给出全拼与首字母。
#[cfg(test)]
pub fn spellings(name_lower: &str) -> Vec<String> {
    spellings_owned(name_lower)
        .into_iter()
        .map(|s| s.text)
        .collect()
}

/// 生成全部拼音拼写及其音节边界位图；匹配与高亮共用这一份组合枚举。
pub fn spellings_owned(name_lower: &str) -> Vec<OwnedSpelling> {
    build_all_spellings(name_lower)
        .into_iter()
        .map(|b| OwnedSpelling {
            text: b.text,
            boundaries: b.boundaries,
        })
        .collect()
}

/// 在已生成的拼写中匹配单个纯 ASCII 词（返回是否匹配、是否前缀/完整匹配）。
///
/// 命中必须从音节边界开始；例如 `hang` 不会命中 `changsha` 中 `chang` 的内部。
#[inline]
pub fn match_token_in_spellings<'a>(
    spellings_iter: impl Iterator<Item = SpellingRef<'a>>,
    needle_lower: &str,
) -> Option<bool> {
    if needle_lower.is_empty() {
        return None;
    }
    let finder = memmem::Finder::new(needle_lower.as_bytes());
    let mut matched = false;
    let mut is_prefix_or_exact = false;
    for sp in spellings_iter {
        let hay = sp.text.as_bytes();
        let mut from = 0usize;
        while from + needle_lower.len() <= hay.len() {
            let Some(rel) = finder.find(&hay[from..]) else {
                break;
            };
            let pos = from + rel;
            if sp.is_boundary(pos) {
                matched = true;
                if pos == 0 {
                    is_prefix_or_exact = true;
                }
                break;
            }
            from = pos + 1;
        }
        if is_prefix_or_exact {
            break;
        }
    }
    matched.then_some(is_prefix_or_exact)
}

/// 便捷入口：按名字现算拼写并做边界感知匹配（供 Overlay 等非 `pinyin_arena` 路径）。
pub fn match_token_in_name(name_lower: &str, needle_lower: &str) -> Option<bool> {
    let owned = spellings_owned(name_lower);
    match_token_in_spellings(owned.iter().map(OwnedSpelling::as_ref), needle_lower)
}

/// 仅对最终入选 Top-K 的命中执行：把拼音命中的片段反查为原文 `name_orig` 中的 UTF-8 字节区间。
///
/// 与 [`match_token_in_spellings`] 使用同一组读音组合与同一套音节边界规则，因此
/// “能命中”与“能高亮”严格一致（含第三读音/多组多音字组合）。
pub fn pinyin_match_byte_spans(name_orig: &str, needle_lower: &str) -> Vec<(usize, usize)> {
    if needle_lower.is_empty() || !has_han(name_orig) {
        return Vec::new();
    }
    let tbl = table();
    let chars: Vec<(usize, usize, char)> = name_orig
        .char_indices()
        .map(|(start, ch)| (start, start + ch.len_utf8(), ch))
        .collect();
    let char_readings: Vec<&[&'static str]> =
        chars.iter().map(|&(_, _, ch)| tbl.readings(ch)).collect();
    let combos = reading_combos(&char_readings);
    let needle_bytes = needle_lower.as_bytes();
    let finder = memmem::Finder::new(needle_bytes);

    for combo in &combos {
        for mode in [SpellingMode::Full, SpellingMode::Initials] {
            let built = build_spelling(&chars, &char_readings, combo, mode);
            let hay = built.text.as_bytes();
            if needle_bytes.len() > hay.len() {
                continue;
            }
            let mut spans = Vec::new();
            let mut from = 0usize;
            while from + needle_bytes.len() <= hay.len() {
                let Some(rel) = finder.find(&hay[from..]) else {
                    break;
                };
                let start_b = from + rel;
                if !bitmap_is_boundary(&built.boundaries, start_b) {
                    from = start_b + 1;
                    continue;
                }
                let end_b = start_b + needle_bytes.len();
                let first_ci = built.origin[start_b];
                let last_ci = built.origin[end_b - 1];
                spans.push((chars[first_ci].0, chars[last_ci].1));
                from = start_b + 1;
            }
            if !spans.is_empty() {
                return spans;
            }
        }
    }
    Vec::new()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::text::byte_span_to_utf16;

    fn matched(name_lower: &str, token: &str) -> Option<bool> {
        match_token_in_name(name_lower, token)
    }

    #[test]
    fn full_pinyin_and_initials_match_chinese_names() {
        let sp = spellings("报告.docx");
        assert!(sp.iter().any(|s| s == "baogao.docx"));
        assert!(sp.iter().any(|s| s == "bg.docx"));
        let owned = spellings_owned("报告.docx");
        assert_eq!(
            match_token_in_spellings(owned.iter().map(OwnedSpelling::as_ref), "baogao"),
            Some(true)
        );
        assert_eq!(
            match_token_in_spellings(owned.iter().map(OwnedSpelling::as_ref), "bg"),
            Some(true)
        );
        assert_eq!(matched("报告.docx", "gao"), Some(false));
        assert_eq!(matched("报告.docx", "gaogao"), None);
    }

    #[test]
    fn polyphonic_characters_match_both_readings() {
        let bank = spellings("银行流水.xlsx");
        assert!(bank.iter().any(|s| s.starts_with("yinxing")));
        assert!(bank.iter().any(|s| s.starts_with("yinhang")));

        let cq = spellings("重庆方案.pdf");
        assert!(cq.iter().any(|s| s.starts_with("chongqing")) || cq.iter().any(|s| s.starts_with("zhongqing")));
        assert!(cq.iter().any(|s| s.starts_with("cq")) || cq.iter().any(|s| s.starts_with("zq")));

        // 三音字「着 zhao/zhe/zhuo」的第三读音 zhuo 也必须可达
        let zhuo = spellings("着陆.txt");
        assert!(zhuo.iter().any(|s| s.starts_with("zhuolu")));
    }

    #[test]
    fn third_reading_matches_and_highlights_the_same_combination() {
        let name = "着陆.txt";
        assert_eq!(matched(name, "zhuolu"), Some(true));
        assert_eq!(matched(name, "zhaolu"), Some(true));
        let owned = spellings_owned(name);
        assert_eq!(
            match_token_in_spellings(owned.iter().map(OwnedSpelling::as_ref), "zhuolu"),
            Some(true)
        );

        let spans = pinyin_match_byte_spans(name, "zhuolu");
        assert_eq!(spans, vec![(0, 6)], "着陆 must be highlighted for zhuolu");
        assert_eq!(&name[spans[0].0..spans[0].1], "着陆");
    }

    #[test]
    fn more_than_three_reading_groups_match_and_highlight() {
        let name = "银行重庆长乐.txt";
        // 行/重/长/乐 四个多音字 => 首选 + 4 个备选 = 5 组（>3 组）。
        let sp = spellings(name);
        assert!(sp.len() > 6, "expected >3 groups of full/initial spellings, got {}", sp.len());
        for (token, expected) in [
            ("hang", "行"),
            ("chong", "重"),
            ("zhang", "长"),
            ("yue", "乐"),
        ] {
            assert_eq!(matched(name, token), Some(false), "token={token}");
            let spans = pinyin_match_byte_spans(name, token);
            assert_eq!(spans.len(), 1, "token={token} spans={spans:?}");
            assert_eq!(&name[spans[0].0..spans[0].1], expected, "token={token}");
        }
        // 首选读音同样可高亮。
        for (token, expected) in [("xing", "行"), ("zhong", "重"), ("chang", "长"), ("le", "乐")] {
            let spans = pinyin_match_byte_spans(name, token);
            assert_eq!(spans.len(), 1, "token={token} spans={spans:?}");
            assert_eq!(&name[spans[0].0..spans[0].1], expected, "token={token}");
        }
    }

    #[test]
    fn syllable_boundary_rejects_matches_inside_a_syllable() {
        // `hang` 不应命中“长沙”（chang + sha）的 chang 内部。
        assert_eq!(matched("长沙.txt", "hang"), None);
        assert!(pinyin_match_byte_spans("长沙.txt", "hang").is_empty());
        // `an` 不应命中“项目”（xiang + mu）的 xiang 内部。
        assert_eq!(matched("项目.xlsx", "an"), None);
        assert!(pinyin_match_byte_spans("项目.xlsx", "an").is_empty());

        // 合法读音仍可命中：长沙 = changsha / cs；银行 = yinhang / yinxing。
        assert_eq!(matched("长沙.txt", "changsha"), Some(true));
        assert_eq!(matched("长沙.txt", "cs"), Some(true));
        assert_eq!(matched("长沙.txt", "sha"), Some(false));
        assert_eq!(matched("银行.xlsx", "hang"), Some(false));
        assert_eq!(matched("银行.xlsx", "xing"), Some(false));
        assert_eq!(matched("银行.xlsx", "yinhang"), Some(true));
        assert_eq!(matched("银行.xlsx", "yinxing"), Some(true));
        let bank_spans = pinyin_match_byte_spans("银行.xlsx", "hang");
        assert_eq!(&"银行.xlsx"[bank_spans[0].0..bank_spans[0].1], "行");
    }

    #[test]
    fn syllable_boundary_accepts_legitimate_xiaoming_matches() {
        let name = "小明.txt";
        assert_eq!(matched(name, "xiaoming"), Some(true));
        assert_eq!(matched(name, "xiao"), Some(true));
        assert_eq!(matched(name, "ming"), Some(false)); // 非前缀，但仍是边界命中
        assert_eq!(matched(name, "xm"), Some(true));
        assert_eq!(matched(name, "m"), Some(false));
        let spans = pinyin_match_byte_spans(name, "ming");
        assert_eq!(&name[spans[0].0..spans[0].1], "明");
        // 音节内部仍应拒绝：`ao` 不在 xiao 的边界上。
        assert_eq!(matched(name, "ao"), None);
        assert!(pinyin_match_byte_spans(name, "ao").is_empty());
        // 西安 = xi + an：`an` 落在 an 的音节边界，允许命中。
        assert_eq!(matched("西安.txt", "an"), Some(false));
        let spans = pinyin_match_byte_spans("西安.txt", "an");
        assert_eq!(&"西安.txt"[spans[0].0..spans[0].1], "安");
    }

    #[test]
    fn pinyin_highlight_maps_back_to_original_han_and_emoji() {
        let name = "🔥2026年度报告.docx";
        let spans = pinyin_match_byte_spans(name, "bg");
        assert_eq!(spans.len(), 1);
        let (sb, eb) = spans[0];
        assert_eq!(&name[sb..eb], "报告");
        let (u16s, u16e) = byte_span_to_utf16(name, sb, eb);
        let units: Vec<u16> = name.encode_utf16().skip(u16s).take(u16e - u16s).collect();
        assert_eq!(String::from_utf16(&units).unwrap(), "报告");
    }

    #[test]
    fn pure_ascii_has_no_han_and_no_spellings() {
        assert!(!has_han("report_2026.pdf"));
        assert!(spellings("report_2026.pdf").is_empty());
        assert_eq!(match_token_in_name("report_2026.pdf", "report"), None);
    }
}
