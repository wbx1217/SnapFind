//! Clean-room Chinese Pinyin module for SnapFind.
//!
//! Data source: `native/data/pinyin.txt` (generated from Unicode CLDR Han-Latin)
//! and `native/data/pinyin-poly.txt` (common polyphonic characters).

use memchr::memmem;
use std::sync::OnceLock;

const FIRST_HAN: u32 = 0x4E00;
const LAST_HAN: u32 = 0x9FFF;
const IN_POLY: u16 = 0x8000;
const MAX_SPELLINGS: usize = 6;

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

/// 生成最多 `MAX_SPELLINGS` 组拼音拼写（不含原文）：
/// - 首选读音：全拼 + 首字母
/// - 若存在多音字，取前两个多音位各展开一组备选全拼 + 首字母
pub fn spellings(name_lower: &str) -> Vec<String> {
    if !has_han(name_lower) {
        return Vec::new();
    }
    let tbl = table();
    let chars: Vec<char> = name_lower.chars().collect();
    let char_readings: Vec<&[&'static str]> = chars.iter().map(|&c| tbl.readings(c)).collect();

    // 构建最多 4 组读音组合（首选 + 最多 3 个多音字单点备选，覆盖三音字如「着 zhao/zhe/zhuo」）。
    let mut combos: Vec<Vec<usize>> = Vec::with_capacity(4);
    combos.push(vec![0; chars.len()]);
    'outer: for (pos, readings) in char_readings.iter().enumerate() {
        for alt_idx in 1..readings.len() {
            let mut alt = vec![0; chars.len()];
            alt[pos] = alt_idx;
            combos.push(alt);
            if combos.len() >= 4 {
                break 'outer;
            }
        }
    }

    let mut out: Vec<String> = Vec::with_capacity(MAX_SPELLINGS);
    for combo in &combos {
        if out.len() >= MAX_SPELLINGS {
            break;
        }
        let mut full = String::with_capacity(name_lower.len() * 2);
        let mut init = String::with_capacity(chars.len());
        for (i, &ch) in chars.iter().enumerate() {
            let readings = char_readings[i];
            if readings.is_empty() {
                let lc = ch.to_ascii_lowercase();
                full.push(lc);
                init.push(lc);
            } else {
                let syl = readings[combo[i].min(readings.len() - 1)];
                full.push_str(syl);
                if let Some(first) = syl.chars().next() {
                    init.push(first);
                }
            }
        }
        if !full.is_empty() && !out.contains(&full) {
            out.push(full);
        }
        if out.len() < MAX_SPELLINGS && !init.is_empty() && !out.contains(&init) {
            out.push(init);
        }
    }
    out
}

/// 在已生成的拼写中匹配单个纯 ASCII 词（返回是否匹配、是否前缀/完整匹配）。
#[inline]
pub fn match_token_in_spellings<'a>(
    mut spellings_iter: impl Iterator<Item = &'a str>,
    needle_lower: &str,
) -> Option<bool> {
    let finder = memmem::Finder::new(needle_lower.as_bytes());
    let mut matched = false;
    let mut is_prefix_or_exact = false;
    for sp in &mut spellings_iter {
        if let Some(pos) = finder.find(sp.as_bytes()) {
            matched = true;
            if pos == 0 {
                is_prefix_or_exact = true;
                break;
            }
        }
    }
    matched.then_some(is_prefix_or_exact)
}

/// 仅对最终入选 Top-K 的命中执行：把拼音命中的片段反查为原文 `name_orig` 中的 UTF-8 字节区间。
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

    let mut combos: Vec<Vec<usize>> = Vec::with_capacity(3);
    combos.push(vec![0; chars.len()]);
    for (pos, readings) in char_readings.iter().enumerate() {
        if readings.len() > 1 {
            let mut alt = vec![0; chars.len()];
            alt[pos] = 1;
            combos.push(alt);
            if combos.len() >= 3 {
                break;
            }
        }
    }

    let finder = memmem::Finder::new(needle_lower.as_bytes());
    let needle_bytes = needle_lower.as_bytes();

    for full_mode in [true, false] {
        for combo in &combos {
            let mut text = String::with_capacity(name_orig.len() * 2);
            let mut origin: Vec<usize> = Vec::with_capacity(name_orig.len() * 2);
            for (ci, &(_, _, ch)) in chars.iter().enumerate() {
                let readings = char_readings[ci];
                if readings.is_empty() {
                    let lc = ch.to_ascii_lowercase();
                    let before = text.len();
                    text.push(lc);
                    for _ in before..text.len() {
                        origin.push(ci);
                    }
                } else {
                    let syl = readings[combo[ci].min(readings.len() - 1)];
                    if full_mode {
                        for b in syl.bytes() {
                            text.push(b as char);
                            origin.push(ci);
                        }
                    } else if let Some(first) = syl.bytes().next() {
                        text.push(first as char);
                        origin.push(ci);
                    }
                }
            }

            let hay = text.as_bytes();
            let mut spans = Vec::new();
            let mut from = 0;
            while from + needle_bytes.len() <= hay.len() {
                let Some(rel) = finder.find(&hay[from..]) else {
                    break;
                };
                let start_b = from + rel;
                let end_b = start_b + needle_bytes.len();
                let first_ci = origin[start_b];
                let last_ci = origin[end_b - 1];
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

    #[test]
    fn full_pinyin_and_initials_match_chinese_names() {
        let sp = spellings("报告.docx");
        assert!(sp.iter().any(|s| s == "baogao.docx"));
        assert!(sp.iter().any(|s| s == "bg.docx"));
        assert_eq!(match_token_in_spellings(sp.iter().map(String::as_str), "baogao"), Some(true));
        assert_eq!(match_token_in_spellings(sp.iter().map(String::as_str), "bg"), Some(true));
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
    }
}
