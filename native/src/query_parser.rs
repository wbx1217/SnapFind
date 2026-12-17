//! Clean-room unified query syntax parser for SnapFind.
//!
//! Supported syntax:
//! - `ext:pdf;docx`, `*.png`
//! - `type:image;video`, `type:doc` (English & Chinese aliases)
//! - `size:>10mb`, `size:<1kb`, `size:1mb..50mb`, `size:large`
//! - `dm:today`, `dm:7d`, `dm:24h`, `dm:2026-11`, `dm:>2026-01-01`, `dm:今天`, `dm:本周`, `dm:本月`
//! - `file:`, `folder:`
//! - `docs/report` or `docs\report` (dir segment + name segment)
//! - `'report` (strict literal match: disables pinyin and similar results)
//! - `"due date"` (quoted phrase)
//! - Unknown `foo:` stays ordinary filename text.
//!
//! Semantics of repeated / incomplete filters:
//! - `size:`, `dm:`, `in:` intersect when repeated (never last-wins); an empty
//!   intersection sets [`ParsedQuery::impossible`] and the query engine returns
//!   zero hits. Reverse ranges such as `size:50mb..1mb` are impossible, not swapped.
//! - `file:` + `folder:` conflict is impossible; repeated `type:` stays a union.
//! - Empty `ext:` / `ext:;` (and `type:` with no valid type) is not treated as
//!   "no filter" (which would return every file): it degrades to ordinary filename
//!   text exactly like an unknown `foo:` key, so it matches no real file.
//! - `dm:` yields `[start, end)`; relative ranges (`7d`, `24h`, `2w`) end at `now + 1s`
//!   so future mtimes are not matched, and calendar dates are validated
//!   (`2026-02-31` is rejected instead of rolling into March).

use crate::file_kind::{
    KIND_ARCHIVE, KIND_CODE, KIND_DOCUMENT, KIND_FOLDER, KIND_IMAGE, KIND_VIDEO, KIND_AUDIO,
};
use memchr::memmem;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ItemKindFilter {
    File,
    Folder,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SearchMode {
    Primary = 0,
    SimilarOnly = 1,
}

impl SearchMode {
    pub fn from_u32(v: u32) -> Self {
        if v == 1 {
            SearchMode::SimilarOnly
        } else {
            SearchMode::Primary
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ParsedQuery {
    /// 原始文件名关键词（已剔除语法前缀，保留小写化前文本供展示/分析）。
    pub name_tokens: Vec<String>,
    /// 若包含 `dir/name` 语法，存储父路径过滤词（小写）。
    pub dir_tokens: Vec<String>,
    /// 若包含 `in:"/abs/dir"` 语法，限定结果必须位于该目录下（精确前缀匹配，无尾部斜杠）。
    pub dir_prefix: Option<String>,
    /// `ext:` / `*.` 提取出的后缀白名单（小写、无点）。
    pub exts: Vec<String>,
    /// `type:` 提取出的类型位掩码（`0` 表示未指定）。
    pub type_mask: u32,
    /// `size:` 提取出的闭区间 `[min, max]`（字节）。
    pub size_range: Option<(u64, u64)>,
    /// `dm:` 提取出的闭开区间 `[start_sec, end_sec)`（Unix 秒）。
    pub mtime_range: Option<(i64, i64)>,
    /// `file:` / `folder:`。
    pub item_kind: Option<ItemKindFilter>,
    /// 是否强制严格字面匹配（`'keyword`）：关闭拼音与相似结果。
    pub strict_literal: bool,
    /// 过滤条件互相矛盾或形成空区间（反向 `size:`/`dm:`、`file:` 与 `folder:` 冲突、
    /// 多个 `in:` 无公共路径前缀等）。为 `true` 时查询引擎必须直接返回零命中。
    pub impossible: bool,
}

impl ParsedQuery {
    #[cfg(test)]
    pub fn has_metadata_filters(&self) -> bool {
        self.size_range.is_some() || self.mtime_range.is_some()
    }
}

const KB: u64 = 1024;
const MB: u64 = 1024 * KB;
const GB: u64 = 1024 * MB;
const DAY_SECS: i64 = 86_400;

/// 解析完整查询字符串。`now_sec` 为当前 Unix 秒，`utc_offset_sec` 为本地时区相对 UTC 的偏移秒数（如 UTC+8 为 +28800）。
pub fn parse_query(input: &str, now_sec: i64, utc_offset_sec: i64) -> ParsedQuery {
    let mut out = ParsedQuery::default();
    let atoms = split_atoms(input);

    for raw_atom in atoms {
        if raw_atom.is_empty() {
            continue;
        }
        // 引号包裹的内容直接作为文件名词，不做语法解析。
        if raw_atom.starts_with('"') && raw_atom.ends_with('"') && raw_atom.len() >= 2 {
            let inner = &raw_atom[1..raw_atom.len() - 1];
            push_name_segment(&mut out, inner);
            continue;
        }

        // `'keyword` 强制字面匹配
        if let Some(rest) = raw_atom.strip_prefix('\'') {
            out.strict_literal = true;
            if !rest.is_empty() {
                push_name_segment(&mut out, rest);
            }
            continue;
        }

        // `*.ext` 语法
        if let Some(ext_part) = raw_atom.strip_prefix("*.") {
            if !ext_part.is_empty()
                && !ext_part.contains(['/', '\\'])
                && push_exts(&mut out.exts, ext_part)
            {
                continue;
            }
        }

        // `key:value` / `key：value` 语法（兼容中文全角冒号）
        if let Some((key, val)) = raw_atom.split_once([':', '：']) {
            let key_lower = key.to_ascii_lowercase();
            match key_lower.as_str() {
                "ext" => {
                    // 只有至少一个有效后缀时才消费该语法；`ext:`/`ext:;` 与 `type:` 一样
                    // 退化为普通文件名词（而不是变成“无过滤=全部命中”）。
                    if push_exts(&mut out.exts, val) {
                        continue;
                    }
                }
                "type" => {
                    if let Some(mask) = parse_type_list(val) {
                        out.type_mask |= mask;
                        continue;
                    }
                }
                "size" => {
                    if let Some(range) = parse_size_range(val) {
                        let merged = match out.size_range {
                            Some(prev) => (prev.0.max(range.0), prev.1.min(range.1)),
                            None => range,
                        };
                        if merged.0 > merged.1 {
                            out.impossible = true;
                        }
                        out.size_range = Some(merged);
                        set_item_kind(&mut out, ItemKindFilter::File);
                        continue;
                    }
                }
                "dm" => {
                    if let Some(range) = parse_dm_range(val, now_sec, utc_offset_sec) {
                        let merged = match out.mtime_range {
                            Some(prev) => (prev.0.max(range.0), prev.1.min(range.1)),
                            None => range,
                        };
                        if merged.0 >= merged.1 {
                            out.impossible = true;
                        }
                        out.mtime_range = Some(merged);
                        continue;
                    }
                }
                "file" => {
                    set_item_kind(&mut out, ItemKindFilter::File);
                    if !val.is_empty() {
                        push_name_segment(&mut out, val);
                    }
                    continue;
                }
                "folder" | "dir" => {
                    set_item_kind(&mut out, ItemKindFilter::Folder);
                    if !val.is_empty() {
                        push_name_segment(&mut out, val);
                    }
                    continue;
                }
                "in" => {
                    let unquoted = val
                        .strip_prefix('"')
                        .and_then(|s| s.strip_suffix('"'))
                        .unwrap_or(val)
                        .trim();
                    let norm = if unquoted.len() > 1 {
                        unquoted.trim_end_matches(['/', '\\'])
                    } else {
                        unquoted
                    };
                    if !norm.is_empty() {
                        match out.dir_prefix.as_deref() {
                            Some(existing) => match common_path_prefix(existing, norm) {
                                Some(common) => out.dir_prefix = Some(common),
                                None => out.impossible = true,
                            },
                            None => out.dir_prefix = Some(norm.to_string()),
                        }
                        continue;
                    }
                }
                _ => {
                    // 未知 `foo:` 一律保留为普通文件名词
                }
            }
        }

        push_name_segment(&mut out, raw_atom);
    }

    out
}

fn set_item_kind(out: &mut ParsedQuery, kind: ItemKindFilter) {
    match out.item_kind {
        Some(existing) if existing != kind => out.impossible = true,
        _ => out.item_kind = Some(kind),
    }
}

/// 路径组件级前缀判断：`dir_path == prefix`，或 `dir_path` 以 `prefix` 开头且下一个字符是
/// 路径分隔符（`/` 或 `\`）。因此 `/rootA` 不会匹配 `/rootAB`，但会匹配 `/rootA/sub`。
pub fn path_is_under_prefix(dir_path: &str, prefix: &str) -> bool {
    if dir_path == prefix {
        return true;
    }
    if prefix == "/" {
        return dir_path.starts_with('/');
    }
    // Windows 盘符根在归一化后可能为 `C:`；仅当后面紧跟分隔符才算位于其下。
    match dir_path.strip_prefix(prefix) {
        Some(rest) => rest.starts_with('/') || rest.starts_with('\\'),
        None => false,
    }
}

/// 两个 `in:` 前缀的路径组件级交集：仅当一方位于另一方之下（或相等）时存在，否则无公共前缀。
fn common_path_prefix(a: &str, b: &str) -> Option<String> {
    // 一方位于另一方之下时，公共前缀是更窄（更深）的那一个。
    if path_is_under_prefix(b, a) {
        Some(b.to_string())
    } else if path_is_under_prefix(a, b) {
        Some(a.to_string())
    } else {
        None
    }
}

fn push_name_segment(out: &mut ParsedQuery, seg: &str) {
    // 处理 `dir/name` 或 `dir\name`
    if seg.contains('/') || seg.contains('\\') {
        let normalized = seg.replace('\\', "/");
        if let Some((dir_part, name_part)) = normalized.rsplit_once('/') {
            for d in dir_part.split('/').filter(|s| !s.is_empty()) {
                let dl = d.to_ascii_lowercase();
                if !out.dir_tokens.contains(&dl) {
                    out.dir_tokens.push(dl);
                }
            }
            if !name_part.is_empty() {
                let nl = name_part.to_ascii_lowercase();
                if !out.name_tokens.contains(&nl) {
                    out.name_tokens.push(nl);
                }
            }
            return;
        }
    }
    let lower = seg.to_ascii_lowercase();
    if !lower.is_empty() && !out.name_tokens.contains(&lower) {
        out.name_tokens.push(lower);
    }
}

fn split_atoms(input: &str) -> Vec<&str> {
    let mut atoms = Vec::new();
    let bytes = input.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() {
            break;
        }
        let start = i;
        let mut in_quotes = false;
        while i < bytes.len() {
            if bytes[i] == b'"' {
                in_quotes = !in_quotes;
                i += 1;
            } else if !in_quotes && bytes[i].is_ascii_whitespace() {
                break;
            } else {
                i += 1;
            }
        }
        atoms.push(&input[start..i]);
    }
    atoms
}

/// 追加后缀白名单；返回是否存在至少一个合法后缀部分（尾部分隔符忽略）。
fn push_exts(out: &mut Vec<String>, raw: &str) -> bool {
    let mut any = false;
    for part in raw.split([';', ',', '|', '；', '，']) {
        let clean = part
            .trim()
            .to_ascii_lowercase()
            .trim_start_matches(['*', '.'])
            .trim_end_matches('.')
            .to_string();
        if !clean.is_empty() {
            any = true;
            if !out.contains(&clean) {
                out.push(clean);
            }
        }
    }
    any
}

fn parse_type_list(val: &str) -> Option<u32> {
    let mut mask = 0u32;
    for part in val.split([';', ',', '|', '；', '，']) {
        let w = part.trim().to_ascii_lowercase();
        // 尾部分隔符/空项忽略（`type:image;` == `type:image`）。
        if w.is_empty() {
            continue;
        }
        let bit = match w.as_str() {
            "folder" | "folders" | "dir" | "文件夹" | "目录" => KIND_FOLDER,
            "doc" | "docs" | "document" | "documents" | "文档" => KIND_DOCUMENT,
            "img" | "image" | "images" | "pic" | "photo" | "图片" | "照片" => KIND_IMAGE,
            "video" | "videos" | "movie" | "视频" => KIND_VIDEO,
            "audio" | "music" | "sound" | "音频" | "音乐" => KIND_AUDIO,
            "archive" | "archives" | "zip" | "压缩包" | "归档" => KIND_ARCHIVE,
            "code" | "source" | "代码" => KIND_CODE,
            _ => return None,
        };
        mask |= bit;
    }
    (mask != 0).then_some(mask)
}

fn parse_size_range(val: &str) -> Option<(u64, u64)> {
    let v = val.trim().to_ascii_lowercase();
    if v.is_empty() {
        return None;
    }
    match v.as_str() {
        "empty" | "空" => return Some((0, 0)),
        "tiny" => return Some((1, 16 * KB)),
        "small" => return Some((16 * KB + 1, MB)),
        "medium" => return Some((MB + 1, 16 * MB)),
        "large" => return Some((16 * MB + 1, 128 * MB)),
        "huge" => return Some((128 * MB + 1, GB)),
        "gigantic" => return Some((GB + 1, u64::MAX)),
        _ => {}
    }

    if let Some((a, b)) = v.split_once("..") {
        if a.is_empty() && b.is_empty() {
            return None;
        }
        let lo = if a.is_empty() { 0 } else { parse_size_bytes(a)? };
        let hi = if b.is_empty() {
            u64::MAX
        } else {
            parse_size_bytes(b)?
        };
        // 反向区间保持原样（lo > hi 表示空区间），绝不交换扩大匹配面。
        return Some((lo, hi));
    }
    if let Some(rest) = v.strip_prefix(">=") {
        return Some((parse_size_bytes(rest)?, u64::MAX));
    }
    if let Some(rest) = v.strip_prefix('>') {
        return Some((parse_size_bytes(rest)?.saturating_add(1), u64::MAX));
    }
    if let Some(rest) = v.strip_prefix("<=") {
        return Some((0, parse_size_bytes(rest)?));
    }
    if let Some(rest) = v.strip_prefix('<') {
        let n = parse_size_bytes(rest)?;
        if n == 0 {
            // `size:<0` 永不匹配任何无符号文件大小（min > max 表示空区间）。
            return Some((u64::MAX, 0));
        }
        return Some((0, n - 1));
    }
    let exact = parse_size_bytes(&v)?;
    Some((exact, exact))
}

fn parse_size_bytes(raw: &str) -> Option<u64> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }
    let split = s
        .find(|c: char| !c.is_ascii_digit() && c != '.')
        .unwrap_or(s.len());
    let num_str = &s[..split];
    let unit = s[split..].trim();
    let val: f64 = num_str.parse().ok()?;
    if !val.is_finite() || val < 0.0 {
        return None;
    }
    let mult: f64 = match unit {
        "" | "b" => 1.0,
        "k" | "kb" => KB as f64,
        "m" | "mb" => MB as f64,
        "g" | "gb" => GB as f64,
        "t" | "tb" => (1024 * GB) as f64,
        _ => return None,
    };
    let res = (val * mult).round();
    if res >= u64::MAX as f64 {
        Some(u64::MAX)
    } else {
        Some(res as u64)
    }
}

fn parse_dm_range(val: &str, now_sec: i64, utc_offset_sec: i64) -> Option<(i64, i64)> {
    let v = val.trim().to_ascii_lowercase();
    if v.is_empty() {
        return None;
    }

    let local_now = now_sec.saturating_add(utc_offset_sec);
    let today_days = local_now.div_euclid(DAY_SECS);
    let today_start_utc = today_days * DAY_SECS - utc_offset_sec;

    match v.as_str() {
        "today" | "今天" => return Some((today_start_utc, today_start_utc + DAY_SECS)),
        "yesterday" | "昨天" => {
            return Some((today_start_utc - DAY_SECS, today_start_utc));
        }
        "thisweek" | "本周" => {
            // 1970-01-01 为周四 (weekday index 3 in Mon=0..Sun=6)
            let wd = (today_days + 3).rem_euclid(7);
            let week_start = today_start_utc - wd * DAY_SECS;
            return Some((week_start, week_start + 7 * DAY_SECS));
        }
        "thismonth" | "本月" => {
            let (y, m, _) = civil_from_days(today_days);
            let start = days_from_civil(y, m, 1) * DAY_SECS - utc_offset_sec;
            let (ny, nm) = if m == 12 { (y + 1, 1) } else { (y, m + 1) };
            let end = days_from_civil(ny, nm, 1) * DAY_SECS - utc_offset_sec;
            return Some((start, end));
        }
        "thisyear" | "今年" => {
            let (y, _, _) = civil_from_days(today_days);
            let start = days_from_civil(y, 1, 1) * DAY_SECS - utc_offset_sec;
            let end = days_from_civil(y + 1, 1, 1) * DAY_SECS - utc_offset_sec;
            return Some((start, end));
        }
        _ => {}
    }

    // 相对时间：`7d` / `24h` / `2w`
    if let Some(num) = v.strip_suffix('h').and_then(|s| s.parse::<i64>().ok()) {
        if num > 0 {
            let delta = num.checked_mul(3600)?;
            return Some((now_sec.saturating_sub(delta), now_sec.saturating_add(1)));
        }
    }
    if let Some(num) = v.strip_suffix('d').and_then(|s| s.parse::<i64>().ok()) {
        if num > 0 {
            let delta = num.checked_mul(DAY_SECS)?;
            return Some((now_sec.saturating_sub(delta), now_sec.saturating_add(1)));
        }
    }
    if let Some(num) = v.strip_suffix('w').and_then(|s| s.parse::<i64>().ok()) {
        if num > 0 {
            let delta = num.checked_mul(7 * DAY_SECS)?;
            return Some((now_sec.saturating_sub(delta), now_sec.saturating_add(1)));
        }
    }

    // 范围 `2026-01..2026-03`
    if let Some((a, b)) = v.split_once("..") {
        let start = if a.is_empty() {
            i64::MIN
        } else {
            parse_date_bounds(a, utc_offset_sec)?.0
        };
        let end = if b.is_empty() {
            i64::MAX
        } else {
            parse_date_bounds(b, utc_offset_sec)?.1
        };
        return Some((start, end));
    }
    if let Some(rest) = v.strip_prefix(">=") {
        return Some((parse_date_bounds(rest, utc_offset_sec)?.0, i64::MAX));
    }
    if let Some(rest) = v.strip_prefix('>') {
        return Some((parse_date_bounds(rest, utc_offset_sec)?.1, i64::MAX));
    }
    if let Some(rest) = v.strip_prefix("<=") {
        return Some((i64::MIN, parse_date_bounds(rest, utc_offset_sec)?.1));
    }
    if let Some(rest) = v.strip_prefix('<') {
        return Some((i64::MIN, parse_date_bounds(rest, utc_offset_sec)?.0));
    }
    parse_date_bounds(&v, utc_offset_sec)
}

/// 解析 `YYYY` / `YYYY-MM` / `YYYY-MM-DD` 为 `[start_utc, end_utc)`。
fn parse_date_bounds(raw: &str, utc_offset_sec: i64) -> Option<(i64, i64)> {
    let parts: Vec<&str> = raw.split('-').collect();
    match parts.len() {
        1 => {
            let y: i32 = parts[0].parse().ok()?;
            if !(1970..=2100).contains(&y) {
                return None;
            }
            let s = days_from_civil(y, 1, 1) * DAY_SECS - utc_offset_sec;
            let e = days_from_civil(y + 1, 1, 1) * DAY_SECS - utc_offset_sec;
            Some((s, e))
        }
        2 => {
            let y: i32 = parts[0].parse().ok()?;
            let m: u32 = parts[1].parse().ok()?;
            if !(1970..=2100).contains(&y) || !(1..=12).contains(&m) {
                return None;
            }
            let s = days_from_civil(y, m, 1) * DAY_SECS - utc_offset_sec;
            let (ny, nm) = if m == 12 { (y + 1, 1) } else { (y, m + 1) };
            let e = days_from_civil(ny, nm, 1) * DAY_SECS - utc_offset_sec;
            Some((s, e))
        }
        3 => {
            let y: i32 = parts[0].parse().ok()?;
            let m: u32 = parts[1].parse().ok()?;
            let d: u32 = parts[2].parse().ok()?;
            if !(1970..=2100).contains(&y)
                || !(1..=12).contains(&m)
                || d == 0
                || d > days_in_month(y, m)
            {
                return None;
            }
            let s = days_from_civil(y, m, d) * DAY_SECS - utc_offset_sec;
            Some((s, s + DAY_SECS))
        }
        _ => None,
    }
}

fn is_leap_year(y: i32) -> bool {
    (y % 4 == 0 && y % 100 != 0) || y % 400 == 0
}

fn days_in_month(y: i32, m: u32) -> u32 {
    match m {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => {
            if is_leap_year(y) {
                29
            } else {
                28
            }
        }
        _ => 0,
    }
}

/// Howard Hinnant civil_from_days / days_from_civil (public domain algorithm).
fn days_from_civil(y: i32, m: u32, d: u32) -> i64 {
    let y = i64::from(y) - i64::from(m <= 2);
    let era = y.div_euclid(400);
    let yoe = y.rem_euclid(400);
    let m = i64::from(m);
    let doy = (153 * (m + if m > 2 { -3 } else { 9 }) + 2) / 5 + i64::from(d) - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

fn civil_from_days(z: i64) -> (i32, u32, u32) {
    let z = z + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = mp + if mp < 10 { 3 } else { -9 };
    let y = y + i64::from(m <= 2);
    (y as i32, m as u32, d as u32)
}

/// 预编译 `dir/name` 路径段匹配器。
pub fn dir_tokens_match(dir_path: &str, finders: &[memmem::Finder<'_>]) -> bool {
    if finders.is_empty() {
        return true;
    }
    let lower = dir_path.to_ascii_lowercase();
    let hay = lower.as_bytes();
    finders.iter().all(|f| f.find(hay).is_some())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_all_supported_syntax_and_unknown_colon_degrades_gracefully() {
        let now = 1_760_000_000; // ~2025-10
        let offset = 8 * 3600;
        let q = parse_query(
            "ext:pdf;docx *.png type:image;文档 size:>10mb dm:7d file: docs/report 'exact foo:bar \"due date\"",
            now,
            offset,
        );
        assert_eq!(q.exts, vec!["pdf", "docx", "png"]);
        assert_eq!(q.type_mask, KIND_IMAGE | KIND_DOCUMENT);
        assert_eq!(q.size_range, Some((10 * MB + 1, u64::MAX)));
        assert_eq!(q.mtime_range, Some((now - 7 * DAY_SECS, now + 1)));
        assert!(!q.impossible);
        assert_eq!(q.item_kind, Some(ItemKindFilter::File));
        assert_eq!(q.dir_tokens, vec!["docs"]);
        assert!(q.strict_literal);
        assert_eq!(
            q.name_tokens,
            vec!["report", "exact", "foo:bar", "due date"]
        );

        let folder_only = parse_query("folder: docs/report", now, offset);
        assert_eq!(folder_only.item_kind, Some(ItemKindFilter::Folder));
        assert!(!folder_only.impossible);
    }

    #[test]
    fn parses_chinese_date_keywords_with_timezone() {
        // 2026-12-14 01:00:00 UTC+8 => 2026-12-13 17:00:00 UTC
        let offset = 8 * 3600;
        let start_2026_12_14_utc8 = days_from_civil(2026, 12, 14) * DAY_SECS - offset;
        let now = start_2026_12_14_utc8 + 3600;
        let q = parse_query("dm:今天", now, offset);
        assert_eq!(
            q.mtime_range,
            Some((start_2026_12_14_utc8, start_2026_12_14_utc8 + DAY_SECS))
        );

        let q_month = parse_query("dm:2026-11", now, offset);
        let nov_start = days_from_civil(2026, 11, 1) * DAY_SECS - offset;
        let dec_start = days_from_civil(2026, 12, 1) * DAY_SECS - offset;
        assert_eq!(q_month.mtime_range, Some((nov_start, dec_start)));
    }

    #[test]
    fn parses_full_width_chinese_colon_and_separators() {
        let q = parse_query("ext：pdf；docx type：图片，视频 size：>10mb dm：7d", 1_700_000_000, 0);
        assert_eq!(q.exts, vec!["pdf", "docx"]);
        assert_eq!(q.type_mask, KIND_IMAGE | KIND_VIDEO);
        assert!(q.size_range.is_some());
        assert!(q.mtime_range.is_some());
        // size: 隐含仅限文件；单独解析 folder: 才是合法目录过滤。
        let qf = parse_query("folder：", 1_700_000_000, 0);
        assert_eq!(qf.item_kind, Some(ItemKindFilter::Folder));
        assert!(!qf.impossible);
        // size: 与 folder: 组合是矛盾条件（文件夹没有大小过滤语义）=> impossible。
        assert!(parse_query("size：>10mb folder：", 1_700_000_000, 0).impossible);
    }

    #[test]
    fn repeated_same_key_filters_intersect_instead_of_last_wins() {
        let now = 1_760_000_000i64;
        let offset = 8 * 3600;

        let size = parse_query("size:>10mb size:<20mb", now, offset);
        assert_eq!(size.size_range, Some((10 * MB + 1, 20 * MB - 1)));
        assert!(!size.impossible);

        let size2 = parse_query("size:>1mb size:>5mb", now, offset);
        assert_eq!(size2.size_range, Some((5 * MB + 1, u64::MAX)));
        assert!(!size2.impossible);

        // 不相交区间 => impossible（引擎直接零命中），而不是保留最后一个条件。
        let size3 = parse_query("size:<1mb size:>10mb", now, offset);
        assert!(size3.impossible);
        assert_eq!(size3.size_range, Some((10 * MB + 1, MB - 1)));

        let dm = parse_query("dm:today dm:yesterday", now, offset);
        assert!(dm.impossible, "today ∩ yesterday is empty");
        let (ds, de) = dm.mtime_range.unwrap();
        assert!(ds >= de);

        let dm2 = parse_query("dm:7d dm:24h", now, offset);
        assert!(!dm2.impossible);
        assert_eq!(dm2.mtime_range, Some((now - DAY_SECS, now + 1)));

        for q in [
            "file: folder:",
            "folder: file:",
            "size:>1mb folder:",
            "folder: size:>1mb",
        ] {
            let p = parse_query(q, now, offset);
            assert!(p.impossible, "{q} must be impossible");
        }
        assert!(!parse_query("file: report", now, offset).impossible);
    }

    #[test]
    fn repeated_in_filters_intersect_by_path_component() {
        let now = 1_760_000_000i64;
        // 无公共前缀：绝不退化成只保留 B。
        let disjoint = parse_query("in:\"/rootA\" in:\"/rootB\"", now, 0);
        assert!(disjoint.impossible);

        // 朴素字符串前缀不是组件前缀：/rootA 不包含 /rootAB。
        let sibling = parse_query("in:\"/rootA\" in:\"/rootAB\"", now, 0);
        assert!(sibling.impossible);

        // 一方位于另一方之下 => 取更窄的公共前缀。
        let nested = parse_query("in:\"/rootA/sub\" in:\"/rootA\"", now, 0);
        assert!(!nested.impossible);
        assert_eq!(nested.dir_prefix.as_deref(), Some("/rootA/sub"));

        let nested2 = parse_query("in:\"/rootA\" in:\"/rootA/sub/deep\"", now, 0);
        assert!(!nested2.impossible);
        assert_eq!(nested2.dir_prefix.as_deref(), Some("/rootA/sub/deep"));

        let same = parse_query("in:\"/rootA/\" in:\"/rootA\"", now, 0);
        assert!(!same.impossible);
        assert_eq!(same.dir_prefix.as_deref(), Some("/rootA"));

        // type: 仍为并集，不受交集规则影响。
        let types = parse_query("type:image type:doc", now, 0);
        assert_eq!(types.type_mask, KIND_IMAGE | KIND_DOCUMENT);
        assert!(!types.impossible);
    }

    #[test]
    fn reverse_size_range_is_impossible_not_swapped() {
        let q = parse_query("size:50mb..1mb", 1_760_000_000, 0);
        assert!(q.impossible);
        assert_eq!(q.size_range, Some((50 * MB, MB)));
        assert!(!parse_query("size:1mb..50mb", 1_760_000_000, 0).impossible);
        assert_eq!(
            parse_query("size:10mb..10mb", 1_760_000_000, 0).size_range,
            Some((10 * MB, 10 * MB))
        );
    }

    #[test]
    fn trailing_separators_are_ignored_and_empty_extdegrades_to_text() {
        let q = parse_query("type:image; ext:pdf;", 1_760_000_000, 0);
        assert_eq!(q.type_mask, KIND_IMAGE);
        assert_eq!(q.exts, vec!["pdf"]);
        assert!(q.name_tokens.is_empty());
        assert!(!q.impossible);

        // 空 ext:/ext:; 不能变成“无过滤 => 全部命中”，而是与空 type: 一样当普通文件名词。
        for raw in ["ext:", "ext:;", "ext:；", "type:", "type:;"] {
            let q = parse_query(raw, 1_760_000_000, 0);
            assert_eq!(q.exts, Vec::<String>::new(), "raw={raw}");
            assert_eq!(q.type_mask, 0, "raw={raw}");
            assert_eq!(q.name_tokens, vec![raw.to_ascii_lowercase()], "raw={raw}");
        }
        // `*.` 同样不能退化成“无过滤=>全部命中”。
        let star = parse_query("*.;", 1_760_000_000, 0);
        assert!(star.exts.is_empty());
        assert_eq!(star.name_tokens, vec!["*.;"]);
    }

    #[test]
    fn calendar_dates_are_validated_instead_of_rolling_over() {
        let now = 1_770_000_000i64; // 2026-02
        let offset = 0;
        assert!(parse_query("dm:2026-02-31", now, offset).mtime_range.is_none());
        assert!(parse_query("dm:2026-02-29", now, offset).mtime_range.is_none());
        assert!(parse_query("dm:2026-04-31", now, offset).mtime_range.is_none());
        assert!(parse_query("dm:2026-13-01", now, offset).mtime_range.is_none());

        // 闰年 2 月 29 日合法。
        let leap_start = days_from_civil(2024, 2, 29) * DAY_SECS;
        let q_leap = parse_query("dm:2024-02-29", now, offset);
        assert_eq!(q_leap.mtime_range, Some((leap_start, leap_start + DAY_SECS)));
        assert!(!q_leap.impossible);

        // 月末 2 月 28 日合法。
        let feb28 = days_from_civil(2026, 2, 28) * DAY_SECS;
        assert_eq!(
            parse_query("dm:2026-02-28", now, offset).mtime_range,
            Some((feb28, feb28 + DAY_SECS))
        );
    }

    #[test]
    fn relative_time_upper_bound_is_now() {
        let now = 1_760_000_000i64;
        for (raw, delta) in [
            ("24h", 24 * 3600),
            ("7d", 7 * DAY_SECS),
            ("2w", 14 * DAY_SECS),
        ] {
            let q = parse_query(&format!("dm:{raw}"), now, 0);
            assert_eq!(q.mtime_range, Some((now - delta, now + 1)), "raw={raw}");
            assert!(!q.impossible);
        }
    }
}
