//! Clean-room Frecency store (frequency + recency decay) for SnapFind.
//!
//! - 14-day half-life exponential decay
//! - 30-second repeat deduplication
//! - Max 500 items, forgetting items below 0.05
//! - Persisted to `filesDir/frecency.json` with atomic temp-file rename

use rustc_hash::FxHashMap;
use std::fs;
use std::path::Path;

pub const HALF_LIFE_SECS: u64 = 14 * 24 * 60 * 60;
pub const REPEAT_GAP_SECS: u64 = 30;
pub const MAX_ITEMS: usize = 500;
pub const FORGET_BELOW: f64 = 0.05;
pub const FRECENCY_FILE: &str = "frecency.json";

#[derive(Clone, Debug, PartialEq)]
pub struct Visit {
    pub path: String,
    pub is_dir: bool,
    pub weight: f64,
    pub last_sec: u64,
}

impl Visit {
    #[inline]
    pub fn value_at(&self, now_sec: u64) -> f64 {
        decay_weight(self.weight, now_sec.saturating_sub(self.last_sec))
    }
}

#[inline]
pub fn decay_weight(weight: f64, elapsed_secs: u64) -> f64 {
    let half_lives = elapsed_secs as f64 / HALF_LIFE_SECS as f64;
    weight * 0.5_f64.powf(half_lives)
}

#[derive(Clone, Debug)]
pub struct FrecencyStore {
    enabled: bool,
    items: FxHashMap<String, Visit>,
    cap: usize,
}

impl Default for FrecencyStore {
    fn default() -> Self {
        Self::with_cap(MAX_ITEMS)
    }
}

impl FrecencyStore {
    pub fn with_cap(cap: usize) -> Self {
        Self {
            enabled: true,
            items: FxHashMap::default(),
            cap: cap.max(1),
        }
    }

    pub fn is_enabled(&self) -> bool {
        self.enabled
    }

    pub fn set_enabled(&mut self, enabled: bool) {
        self.enabled = enabled;
    }

    pub fn len(&self) -> usize {
        self.items.len()
    }

    pub fn record(&mut self, path: &str, is_dir: bool, now_sec: u64) -> bool {
        if !self.enabled || path.is_empty() {
            return false;
        }
        if let Some(existing) = self.items.get_mut(path) {
            let is_repeat =
                existing.weight > 0.0 && now_sec.saturating_sub(existing.last_sec) < REPEAT_GAP_SECS;
            if is_repeat {
                existing.is_dir = is_dir;
                return false;
            }
            existing.weight = existing.value_at(now_sec) + 1.0;
            existing.last_sec = existing.last_sec.max(now_sec);
            existing.is_dir = is_dir;
        } else {
            self.items.insert(
                path.to_string(),
                Visit {
                    path: path.to_string(),
                    is_dir,
                    weight: 1.0,
                    last_sec: now_sec,
                },
            );
        }
        if self.items.len() > self.cap {
            self.prune(now_sec);
        }
        true
    }

    #[cfg(test)]
    #[inline]
    pub fn weight_of(&self, path: &str, now_sec: u64) -> f64 {
        if !self.enabled {
            return 0.0;
        }
        self.items
            .get(path)
            .map_or(0.0, |v| v.value_at(now_sec))
    }

    /// 导出只读快照，供一次搜索期间无锁查分。
    pub fn snapshot_weights(&self, now_sec: u64) -> FxHashMap<String, f64> {
        if !self.enabled || self.items.is_empty() {
            return FxHashMap::default();
        }
        let mut out = FxHashMap::with_capacity_and_hasher(self.items.len(), Default::default());
        for (k, v) in &self.items {
            let val = v.value_at(now_sec);
            if val >= FORGET_BELOW {
                out.insert(k.clone(), val);
            }
        }
        out
    }

    pub fn clear(&mut self) {
        self.items.clear();
    }

    pub fn prune(&mut self, now_sec: u64) {
        self.items
            .retain(|_, v| v.value_at(now_sec) >= FORGET_BELOW);
        if self.items.len() <= self.cap {
            return;
        }
        let mut ranked: Vec<(String, f64, u64)> = self
            .items
            .iter()
            .map(|(k, v)| (k.clone(), v.value_at(now_sec), v.last_sec))
            .collect();
        ranked.sort_by(|a, b| {
            b.1.partial_cmp(&a.1)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then_with(|| b.2.cmp(&a.2))
        });
        for (k, _, _) in ranked.into_iter().skip(self.cap) {
            self.items.remove(&k);
        }
    }

    pub fn to_json(&self) -> String {
        let mut visits: Vec<&Visit> = self.items.values().collect();
        visits.sort_by(|a, b| {
            b.last_sec
                .cmp(&a.last_sec)
                .then_with(|| a.path.cmp(&b.path))
        });
        let mut out = String::with_capacity(visits.len() * 80 + 48);
        out.push_str("{\"v\":1,\"enabled\":");
        out.push_str(if self.enabled { "true" } else { "false" });
        out.push_str(",\"items\":[");
        for (i, v) in visits.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            out.push_str("{\"p\":");
            push_json_str(&mut out, &v.path);
            out.push_str(",\"d\":");
            out.push_str(if v.is_dir { "true" } else { "false" });
            out.push_str(",\"w\":");
            out.push_str(&format!("{:.6}", v.weight));
            out.push_str(",\"t\":");
            out.push_str(&v.last_sec.to_string());
            out.push('}');
        }
        out.push_str("]}");
        out
    }

    pub fn from_json(raw: &str, now_sec: u64) -> Self {
        let mut store = Self::default();
        let trimmed = raw.trim();
        if !trimmed.starts_with('{') || !trimmed.ends_with('}') {
            return store;
        }
        if let Some(enabled) = parse_bool_field(trimmed, "\"enabled\":") {
            store.enabled = enabled;
        }
        let Some(items_pos) = trimmed.find("\"items\":[") else {
            return store;
        };
        let mut rest = &trimmed[items_pos + "\"items\":[".len()..];
        while let Some(obj_start) = rest.find('{') {
            rest = &rest[obj_start + 1..];
            let Some(obj_end) = find_object_end(rest) else {
                break;
            };
            let obj = &rest[..obj_end];
            rest = &rest[obj_end + 1..];
            if let Some(visit) = parse_visit_obj(obj) {
                if visit.weight.is_finite() && visit.weight > 0.0 && !visit.path.is_empty() {
                    store.items.insert(visit.path.clone(), visit);
                }
            }
        }
        store.prune(now_sec);
        store
    }

    pub fn load_file(path: &Path, now_sec: u64) -> Self {
        let Ok(raw) = fs::read_to_string(path) else {
            return Self::default();
        };
        Self::from_json(&raw, now_sec)
    }

    pub fn save_file(&self, path: &Path) -> std::io::Result<()> {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let tmp = path.with_extension(format!(
            "json.tmp.{}.{}",
            std::process::id(),
            now_nanos()
        ));
        let json = self.to_json();
        fs::write(&tmp, json.as_bytes())?;
        if let Err(err) = fs::rename(&tmp, path) {
            let _ = fs::remove_file(&tmp);
            return Err(err);
        }
        Ok(())
    }
}

fn now_nanos() -> u128 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos())
}

fn push_json_str(out: &mut String, s: &str) {
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                out.push_str(&format!("\\u{:04x}", c as u32));
            }
            c => out.push(c),
        }
    }
    out.push('"');
}

fn parse_bool_field(src: &str, key: &str) -> Option<bool> {
    let pos = src.find(key)?;
    let tail = src[pos + key.len()..].trim_start();
    if tail.starts_with("true") {
        Some(true)
    } else if tail.starts_with("false") {
        Some(false)
    } else {
        None
    }
}

fn find_object_end(s: &str) -> Option<usize> {
    let bytes = s.as_bytes();
    let mut in_str = false;
    let mut esc = false;
    for (i, &b) in bytes.iter().enumerate() {
        if esc {
            esc = false;
            continue;
        }
        if in_str {
            if b == b'\\' {
                esc = true;
            } else if b == b'"' {
                in_str = false;
            }
            continue;
        }
        match b {
            b'"' => in_str = true,
            b'}' => return Some(i),
            _ => {}
        }
    }
    None
}

fn parse_visit_obj(obj: &str) -> Option<Visit> {
    let path = parse_str_field(obj, "\"p\":")?;
    let is_dir = parse_bool_field(obj, "\"d\":").unwrap_or(false);
    let weight = parse_num_field(obj, "\"w\":")?.parse::<f64>().ok()?;
    let last_sec = parse_num_field(obj, "\"t\":")?.parse::<u64>().ok()?;
    Some(Visit {
        path,
        is_dir,
        weight,
        last_sec,
    })
}

fn parse_str_field(obj: &str, key: &str) -> Option<String> {
    let pos = obj.find(key)?;
    let tail = obj[pos + key.len()..].trim_start();
    let mut chars = tail.chars();
    if chars.next()? != '"' {
        return None;
    }
    let mut out = String::new();
    while let Some(c) = chars.next() {
        match c {
            '"' => return Some(out),
            '\\' => match chars.next()? {
                '"' => out.push('"'),
                '\\' => out.push('\\'),
                'n' => out.push('\n'),
                'r' => out.push('\r'),
                't' => out.push('\t'),
                'u' => {
                    let mut hex = String::with_capacity(4);
                    for _ in 0..4 {
                        hex.push(chars.next()?);
                    }
                    let cp = u32::from_str_radix(&hex, 16).ok()?;
                    if let Some(uc) = char::from_u32(cp) {
                        out.push(uc);
                    }
                }
                other => out.push(other),
            },
            other => out.push(other),
        }
    }
    None
}

fn parse_num_field<'a>(obj: &'a str, key: &str) -> Option<&'a str> {
    let pos = obj.find(key)?;
    let tail = obj[pos + key.len()..].trim_start();
    let end = tail
        .find(|c: char| c == ',' || c == '}' || c.is_whitespace())
        .unwrap_or(tail.len());
    let slice = &tail[..end];
    (!slice.is_empty()).then_some(slice)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn half_life_decays_to_half_after_14_days() {
        let mut store = FrecencyStore::default();
        let t0 = 1_700_000_000;
        assert!(store.record("/docs/a.pdf", false, t0));
        let w = store.weight_of("/docs/a.pdf", t0 + HALF_LIFE_SECS);
        assert!((w - 0.5).abs() < 1e-6);
    }

    #[test]
    fn repeat_within_30s_counts_once() {
        let mut store = FrecencyStore::default();
        let t0 = 1_700_000_000;
        assert!(store.record("/docs/a.pdf", false, t0));
        assert!(!store.record("/docs/a.pdf", false, t0 + 10));
        let w10 = store.weight_of("/docs/a.pdf", t0 + 10);
        assert!(w10 > 0.99 && w10 <= 1.0);
        assert!(store.record("/docs/a.pdf", false, t0 + 31));
        assert!(store.weight_of("/docs/a.pdf", t0 + 31) > 1.9);
    }

    #[test]
    fn cap_evicts_weakest_items() {
        let mut store = FrecencyStore::with_cap(500);
        let t0 = 1_700_000_000;
        for i in 0..510 {
            store.record(&format!("/docs/f{i}.txt"), false, t0 + i as u64 * 60);
        }
        assert_eq!(store.len(), 500);
        assert_eq!(store.weight_of("/docs/f0.txt", t0 + 510 * 60), 0.0);
        assert!(store.weight_of("/docs/f509.txt", t0 + 510 * 60) > 0.9);
    }

    #[test]
    fn disable_and_clear_work() {
        let mut store = FrecencyStore::default();
        let t0 = 1_700_000_000;
        store.record("/docs/a.pdf", false, t0);
        store.set_enabled(false);
        assert_eq!(store.weight_of("/docs/a.pdf", t0), 0.0);
        assert!(!store.record("/docs/b.pdf", false, t0 + 100));
        store.set_enabled(true);
        store.clear();
        assert_eq!(store.len(), 0);
    }

    #[test]
    fn json_roundtrip_and_corrupt_resilience() {
        let mut store = FrecencyStore::default();
        let t0 = 1_700_000_000;
        store.record("/docs/报告 \"2026\".pdf", false, t0);
        let json = store.to_json();
        let loaded = FrecencyStore::from_json(&json, t0);
        assert_eq!(loaded.len(), 1);
        assert!((loaded.weight_of("/docs/报告 \"2026\".pdf", t0) - 1.0).abs() < 1e-4);

        let corrupt = FrecencyStore::from_json("{broken json!!!", t0);
        assert_eq!(corrupt.len(), 0);
        assert!(corrupt.is_enabled());
    }
}
