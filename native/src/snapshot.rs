//! V4 双文件零拷贝 `mmap` 索引持久化：
//! - `index.v4.<ro_id>.ro`：10 个 8 字节对齐只读平坦段，启动零拷贝映射（< 5ms，0 堆占用）；
//! - `index.v4.meta`：轻量可变元数据侧车（`dir_metas` + `entry_metas`），退后台只重写侧车；
//! - `index.v4.manifest`：极小原子指针文件（`ro_id` + `config_hash`）。
//!
//! 所有写盘均采用「临时文件 → `sync_data` → 原子 `rename`」，旧代 `.ro` 文件在所有在途
//! `MmapGuard` 释放后自动清理，彻底杜绝半写损坏与 `SIGBUS`。

use crate::model::{
    join_dir_name, CompactEntry, DirMeta, IndexBuilder, IndexStore, MetaCell, UniqueName,
};
use crate::ro_store::{pod_slice_as_bytes, MmapGuard, RoBytes, RoSlice};
use std::fs::{self, File};
use std::io::{self, BufWriter, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

/// 历史 V3 快照文件名（升级时自动清理，不残留磁盘垃圾）。
pub const SNAPSHOT_FILE: &str = "filesearch-index.snap";
pub const MANIFEST_FILE: &str = "index.v4.manifest";
const META_FILE: &str = "index.v4.meta";
const RO_PREFIX: &str = "index.v4.";
const RO_SUFFIX: &str = ".ro";

const RO_MAGIC: &[u8; 4] = b"FSR4";
const RO_TRAILER_MAGIC: &[u8; 4] = b"4RSF";
const META_MAGIC: &[u8; 4] = b"FSM4";
const META_TRAILER_MAGIC: &[u8; 4] = b"4MSF";
const MANIFEST_MAGIC: &[u8; 4] = b"FSF4";
const FORMAT_VERSION: u32 = 4;
const ENDIAN_TAG: u32 = 0x0102_0304;
const SECTION_COUNT: usize = 10;

/// Header: magic(4) + ver(4) + endian(4) + pad(4) + ro_id(8) + config_hash(8)
/// + entry_count(4) + dir_count(4) + unique_count(4) + pad(4) + 10 * (off:8, len:8) = 208B（8B 对齐）
const RO_HEADER_LEN: usize = 48 + SECTION_COUNT * 16;
/// Trailer: magic(4) + pad(4) + ro_id(8) + total_bytes(8) = 24B
const RO_TRAILER_LEN: usize = 24;

const FLAG_EVER_VERIFIED: u8 = 1 << 0;

static NEXT_RO_ID: AtomicU64 = AtomicU64::new(0);

fn alloc_ro_id() -> u64 {
    let now_ns = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(1)
        .max(1);
    loop {
        let prev = NEXT_RO_ID.load(Ordering::Relaxed);
        let next = if now_ns > prev {
            now_ns
        } else {
            prev.wrapping_add(1).max(1)
        };
        if NEXT_RO_ID
            .compare_exchange_weak(prev, next, Ordering::Relaxed, Ordering::Relaxed)
            .is_ok()
        {
            return next;
        }
    }
}

#[inline]
fn align8(n: usize) -> usize {
    (n + 7) & !7
}

fn cache_dir_from(path: &Path) -> &Path {
    if path.file_name().and_then(|n| n.to_str()) == Some(SNAPSHOT_FILE) {
        path.parent().unwrap_or(path)
    } else {
        path
    }
}

fn ro_path_for(cache_dir: &Path, ro_id: u64) -> PathBuf {
    cache_dir.join(format!("{RO_PREFIX}{ro_id}{RO_SUFFIX}"))
}

fn meta_path_for(cache_dir: &Path) -> PathBuf {
    cache_dir.join(META_FILE)
}

fn manifest_path_for(cache_dir: &Path) -> PathBuf {
    cache_dir.join(MANIFEST_FILE)
}

/// SnapFind 自有临时文件命名：`<owned target name>.tmp.<pid>.<token>`。
/// 写出目标只可能是 `index.v4.<id>.ro` / `index.v4.meta` / `index.v4.manifest`，
/// 临时文件始终与目标同目录，保证原子 rename。
fn temp_path_for(target: &Path, token: u64) -> PathBuf {
    let mut name = target
        .file_name()
        .map(|n| n.to_os_string())
        .unwrap_or_else(|| std::ffi::OsString::from(format!("{RO_PREFIX}tmp")));
    name.push(format!(".tmp.{}.{}", std::process::id(), token));
    target.with_file_name(name)
}

/// 是否属于 SnapFind 自有命名空间下的临时文件。
///
/// 所有权边界是 `index.v4.` 前缀（当前 writer 产出
/// `index.v4.<id>.ro.tmp.<pid>.<token>` / `index.v4.meta.tmp...` / `index.v4.manifest.tmp...`，
/// 旧版为 `index.v4.<id>.tmp...` / `index.v4.tmp...`）。只有同时带 `.tmp` 结尾或 `.tmp.`
/// 中缀的文件才按残留临时文件清理；共享 cacheDir 中的任意 `other.tmp`、`x.tmp.bak`、
/// `data.tmp.1.2` 等不含该命名空间前缀，因此绝不会被误删。
fn is_owned_temp_name(name: &str) -> bool {
    name.starts_with(RO_PREFIX) && (name.ends_with(".tmp") || name.contains(".tmp."))
}

/// 旧版 V3 快照的临时文件命名：`filesearch-index.snap.<pid>.<tid>.<nanos>.tmp`。
///
/// 只认 SnapFind 自有命名空间 `filesearch-index.snap.*.tmp`（且中段非空、不以点开头/结尾）；
/// 共享 cacheDir 中的 `other.tmp`、`x.tmp.bak`、`filesearch-index.snap.bak` 等不匹配。
fn is_legacy_v3_temp_name(name: &str) -> bool {
    let Some(rest) = name.strip_prefix(SNAPSHOT_FILE) else {
        return false;
    };
    let Some(rest) = rest.strip_prefix('.') else {
        return false;
    };
    let Some(stem) = rest.strip_suffix(".tmp") else {
        return false;
    };
    !stem.is_empty() && !stem.starts_with('.') && !stem.ends_with('.')
}

fn write_atomic_file<F>(target: &Path, write_fn: F) -> io::Result<()>
where
    F: FnOnce(&mut BufWriter<File>) -> io::Result<()>,
{
    if let Some(parent) = target.parent() {
        fs::create_dir_all(parent)?;
    }
    let tmp = temp_path_for(target, alloc_ro_id());
    let res = (|| -> io::Result<()> {
        let file = File::create(&tmp)?;
        let mut writer = BufWriter::with_capacity(256 * 1024, file);
        write_fn(&mut writer)?;
        writer.flush()?;
        writer.get_ref().sync_data()?;
        Ok(())
    })();
    if let Err(err) = res {
        let _ = fs::remove_file(&tmp);
        return Err(err);
    }
    if let Err(err) = fs::rename(&tmp, target) {
        let _ = fs::remove_file(&tmp);
        return Err(err);
    }
    Ok(())
}

/// 加载结果。
pub struct Loaded {
    pub store: IndexStore,
    pub config_matches: bool,
}

/// 写出只读命名空间 `.ro` 文件并返回零拷贝 `Mapped` `IndexStore`（共享原 `Arc<Vec<MetaCell>>` 不丢并发校准进度）。
pub fn save_v4_ro_and_meta(
    cache_dir: &Path,
    store: &IndexStore,
    config_hash: u64,
    saved_at_ms: i64,
) -> io::Result<Option<IndexStore>> {
    let saved_at_sec = saved_at_ms / 1000;
    let dir = cache_dir_from(cache_dir);
    if store.is_empty() {
        let _ = fs::remove_file(manifest_path_for(dir));
        let _ = fs::remove_file(meta_path_for(dir));
        cleanup_stale_files(dir, 0);
        return Ok(None);
    }

    // 已经映射到有效 .ro 文件：仅轻量重写 .meta 侧车 + manifest，不重写 70MB 只读段。
    if store.is_mapped() && store.ro_id() != 0 && ro_path_for(dir, store.ro_id()).exists() {
        write_meta_file(&meta_path_for(dir), store, store.ro_id(), saved_at_sec)?;
        write_manifest_file(&manifest_path_for(dir), store.ro_id(), config_hash)?;
        return Ok(None);
    }

    let ro_id = alloc_ro_id();
    let ro_path = ro_path_for(dir, ro_id);
    write_ro_file(&ro_path, store, ro_id, config_hash)?;
    write_meta_file(&meta_path_for(dir), store, ro_id, saved_at_sec)?;
    write_manifest_file(&manifest_path_for(dir), ro_id, config_hash)?;

    // 立即只读映射并与当前 `metas`/`dir_metas` 共享组装 `Mapped` 实例，释放 ~70MB Owned 堆内存。
    let (dir_metas, metas) = store.share_metas();
    let mapped = open_mapped_ro(
        ro_path,
        ro_id,
        dir_metas,
        metas,
        saved_at_sec,
        store.config_matches_snapshot,
    );
    Ok(mapped)
}

/// 兼容旧 `save(snap_path, store, config_hash, saved_at_ms)` 入口（供单测调用）。
#[cfg(test)]
pub fn save(
    path: &Path,
    store: &IndexStore,
    config_hash: u64,
    saved_at_ms: i64,
) -> io::Result<()> {
    let _ = save_v4_ro_and_meta(path, store, config_hash, saved_at_ms)?;
    Ok(())
}

fn write_ro_file(
    ro_path: &Path,
    store: &IndexStore,
    ro_id: u64,
    config_hash: u64,
) -> io::Result<()> {
    let sec = store.ro_sections();
    let slices: [&[u8]; SECTION_COUNT] = [
        sec.dir_arena,
        pod_slice_as_bytes(sec.dir_str_offsets),
        pod_slice_as_bytes(sec.dir_sorted_ids),
        pod_slice_as_bytes(sec.dir_offsets),
        pod_slice_as_bytes(sec.dir_docs),
        pod_slice_as_bytes(sec.unique_names),
        sec.lower_arena,
        sec.orig_arena,
        sec.pinyin_arena,
        pod_slice_as_bytes(sec.entries),
    ];

    let mut table: [(u64, u64); SECTION_COUNT] = [(0, 0); SECTION_COUNT];
    let mut cursor = align8(RO_HEADER_LEN);
    for i in 0..SECTION_COUNT {
        let len = slices[i].len();
        table[i] = (cursor as u64, len as u64);
        cursor = align8(cursor + len);
    }
    let total_bytes = (cursor + RO_TRAILER_LEN) as u64;

    write_atomic_file(ro_path, |w| {
        w.write_all(RO_MAGIC)?;
        w.write_all(&FORMAT_VERSION.to_le_bytes())?;
        w.write_all(&ENDIAN_TAG.to_le_bytes())?;
        w.write_all(&0u32.to_le_bytes())?;
        w.write_all(&ro_id.to_le_bytes())?;
        w.write_all(&config_hash.to_le_bytes())?;
        w.write_all(&(store.len() as u32).to_le_bytes())?;
        w.write_all(&(store.dir_count() as u32).to_le_bytes())?;
        w.write_all(&(store.unique_name_count() as u32).to_le_bytes())?;
        w.write_all(&0u32.to_le_bytes())?;
        for &(off, len) in &table {
            w.write_all(&off.to_le_bytes())?;
            w.write_all(&len.to_le_bytes())?;
        }

        let zeros = [0u8; 8];
        let mut pos = RO_HEADER_LEN;
        for i in 0..SECTION_COUNT {
            let target_off = table[i].0 as usize;
            if target_off > pos {
                w.write_all(&zeros[..target_off - pos])?;
                pos = target_off;
            }
            w.write_all(slices[i])?;
            pos += slices[i].len();
        }
        let trailer_off = cursor;
        if trailer_off > pos {
            w.write_all(&zeros[..trailer_off - pos])?;
        }
        w.write_all(RO_TRAILER_MAGIC)?;
        w.write_all(&0u32.to_le_bytes())?;
        w.write_all(&ro_id.to_le_bytes())?;
        w.write_all(&total_bytes.to_le_bytes())?;
        Ok(())
    })
}

fn write_meta_file(
    meta_path: &Path,
    store: &IndexStore,
    ro_id: u64,
    saved_at_sec: i64,
) -> io::Result<()> {
    write_atomic_file(meta_path, |w| {
        w.write_all(META_MAGIC)?;
        w.write_all(&FORMAT_VERSION.to_le_bytes())?;
        w.write_all(&ro_id.to_le_bytes())?;
        w.write_all(&saved_at_sec.to_le_bytes())?;
        w.write_all(&(store.dir_count() as u32).to_le_bytes())?;
        w.write_all(&(store.len() as u32).to_le_bytes())?;

        for d in 0..store.dir_count() {
            let (dm, dc) = store.dir_meta(d as u32);
            w.write_all(&dm.to_le_bytes())?;
            w.write_all(&dc.to_le_bytes())?;
        }
        for i in 0..store.len() {
            let cell = &store.metas[i];
            let (size, mtime) = cell.load();
            let flags = if cell.is_ever_verified() {
                FLAG_EVER_VERIFIED
            } else {
                0
            };
            w.write_all(&size.to_le_bytes())?;
            w.write_all(&(mtime as u32).to_le_bytes())?;
            w.write_all(&[flags])?;
        }
        w.write_all(META_TRAILER_MAGIC)?;
        w.write_all(&ro_id.to_le_bytes())?;
        Ok(())
    })
}

fn write_manifest_file(manifest_path: &Path, ro_id: u64, config_hash: u64) -> io::Result<()> {
    write_atomic_file(manifest_path, |w| {
        w.write_all(MANIFEST_MAGIC)?;
        w.write_all(&FORMAT_VERSION.to_le_bytes())?;
        w.write_all(&ro_id.to_le_bytes())?;
        w.write_all(&config_hash.to_le_bytes())?;
        Ok(())
    })
}

fn read_manifest(manifest_path: &Path) -> Option<(u64, u64)> {
    let bytes = fs::read(manifest_path).ok()?;
    if bytes.len() != 24 || &bytes[0..4] != MANIFEST_MAGIC {
        return None;
    }
    let ver = u32::from_le_bytes(bytes[4..8].try_into().ok()?);
    if ver != FORMAT_VERSION {
        return None;
    }
    let ro_id = u64::from_le_bytes(bytes[8..16].try_into().ok()?);
    let cfg_hash = u64::from_le_bytes(bytes[16..24].try_into().ok()?);
    if ro_id == 0 {
        return None;
    }
    Some((ro_id, cfg_hash))
}

struct ValidatedRo {
    guard: Arc<MmapGuard>,
    ro_id: u64,
    config_hash: u64,
    entry_count: usize,
    dir_count: usize,
    dir_arena: RoBytes,
    dir_str_offsets: RoSlice<u32>,
    dir_sorted_ids: RoSlice<u32>,
    dir_offsets: RoSlice<u32>,
    dir_docs: RoSlice<u32>,
    unique_names: RoSlice<UniqueName>,
    lower_arena: RoBytes,
    orig_arena: RoBytes,
    pinyin_arena: RoBytes,
    entries: RoSlice<CompactEntry>,
}

/// 取条目的文件名字节（原始大小写优先，纯小写时共享 unique name）。
fn entry_name_bytes<'a>(
    e: &CompactEntry,
    unique_names: &[UniqueName],
    lower_arena: &'a [u8],
    orig_arena: &'a [u8],
) -> Option<&'a [u8]> {
    if e.orig_off == u32::MAX {
        let u = unique_names.get(e.name_id as usize)?;
        let start = u.lower_off as usize;
        let end = start.checked_add(u.name_len as usize)?;
        lower_arena.get(start..end)
    } else {
        let start = e.orig_off as usize;
        let end = start.checked_add(e.name_len as usize)?;
        orig_arena.get(start..end)
    }
}

/// O(N) 校验 V4 `.ro` 的全部内部引用与字符串合法性（不做全文件 CRC，冷启动成本线性）。
///
/// 覆盖：
/// - 目录 arena：`dir_str_offsets` 单调不减、起点 0、终点等于 arena 长度、每段 UTF-8 合法；
/// - 目录偏移：`dir_offsets` 单调不减、端点一致；
/// - `dir_docs`：是 `0..entry_count` 的排列，每个 doc 的 `parent_id` 指向所属目录，且目录内
///   按原始文件名严格升序（`find_in_dir` 二分查找前提）；
/// - `dir_sorted_ids`：每项 `< dir_count`，按目录路径严格升序（`dir_id_of` 二分查找前提）；
/// - `unique_names`：lower 区间在 `lower_arena` 内且 UTF-8 合法；拼音块结构完整、文本 UTF-8 合法、
///   音节边界位图长度与起止边界合法；
/// - `entries`：`parent_id`/`name_id` 在界内，`name_len` 与唯一名一致，原始名区间在
///   `orig_arena` 内且 UTF-8 合法。
///
/// 任何一项不满足即返回 `None`（调用方丢弃整份 `.ro` 并回退重扫）；通过后所有只读访问器看到的
/// 偏移都在界内、切片都是合法 UTF-8。
#[allow(clippy::too_many_arguments)]
fn validate_ro_sections(
    entry_count: usize,
    dir_count: usize,
    dir_arena: &[u8],
    dir_str_offsets: &[u32],
    dir_sorted_ids: &[u32],
    dir_offsets: &[u32],
    dir_docs: &[u32],
    unique_names: &[UniqueName],
    lower_arena: &[u8],
    orig_arena: &[u8],
    pinyin_arena: &[u8],
    entries: &[CompactEntry],
) -> Option<()> {
    let dir_offsets_len = dir_count.checked_add(1)?;
    if dir_str_offsets.len() != dir_offsets_len
        || dir_offsets.len() != dir_offsets_len
        || dir_sorted_ids.len() != dir_count
        || dir_docs.len() != entry_count
        || entries.len() != entry_count
    {
        return None;
    }

    // 1. 唯一名表：lower 字符串边界 + UTF-8；拼音块结构与边界位图。
    for u in unique_names {
        if u.name_len == 0 {
            return None;
        }
        let start = u.lower_off as usize;
        let end = start.checked_add(u.name_len as usize)?;
        let lower = lower_arena.get(start..end)?;
        std::str::from_utf8(lower).ok()?;

        if u.pinyin_off != u32::MAX {
            let rest = pinyin_arena.get(u.pinyin_off as usize..)?;
            if rest.len() < 5 {
                return None;
            }
            let count = rest[4] as usize;
            if count == 0 {
                return None;
            }
            let mut cur = 5usize;
            for _ in 0..count {
                let len_bytes = rest.get(cur..cur.checked_add(2)?)?;
                let len = u16::from_le_bytes([len_bytes[0], len_bytes[1]]) as usize;
                cur = cur.checked_add(2)?;
                let text = rest.get(cur..cur.checked_add(len)?)?;
                std::str::from_utf8(text).ok()?;
                cur = cur.checked_add(len)?;
                let bmap_len = crate::pinyin::boundary_bitmap_len(len);
                let bmap = rest.get(cur..cur.checked_add(bmap_len)?)?;
                let bit = |off: usize| (bmap[off >> 3] & (1u8 << (off & 7))) != 0;
                if bmap.is_empty() || !bit(0) || !bit(len) {
                    return None;
                }
                cur = cur.checked_add(bmap_len)?;
            }
        }
    }

    // 2. 条目：parent_id/name_id 引用、name_len 一致性、原始名区间与 UTF-8。
    for e in entries {
        if e.parent_id as usize >= dir_count {
            return None;
        }
        let u = unique_names.get(e.name_id as usize)?;
        if e.name_len != u.name_len {
            return None;
        }
        if e.orig_off != u32::MAX {
            let start = e.orig_off as usize;
            let end = start.checked_add(e.name_len as usize)?;
            let orig = orig_arena.get(start..end)?;
            std::str::from_utf8(orig).ok()?;
        }
    }

    // 3. 目录字符串 arena：偏移单调不减、首 0、尾等于 arena 长度，每段 UTF-8 合法。
    if *dir_str_offsets.first()? != 0 {
        return None;
    }
    let mut prev = 0usize;
    for i in 0..dir_count {
        let cur = *dir_str_offsets.get(i + 1)? as usize;
        if cur < prev || cur > dir_arena.len() {
            return None;
        }
        std::str::from_utf8(dir_arena.get(prev..cur)?).ok()?;
        prev = cur;
    }
    if prev != dir_arena.len() {
        return None;
    }

    // 4. CSR 目录偏移：单调整、首 0、尾等于 entry_count。
    if *dir_offsets.first()? != 0 {
        return None;
    }
    let mut prev_off = 0usize;
    for i in 0..dir_count {
        let cur = *dir_offsets.get(i + 1)? as usize;
        if cur < prev_off || cur > entry_count {
            return None;
        }
        prev_off = cur;
    }
    if prev_off != entry_count {
        return None;
    }

    // 5. dir_docs：覆盖全部条目且每个 doc 的 parent_id 与所属目录一致；目录内按名严格升序。
    let mut seen = vec![false; entry_count];
    for d in 0..dir_count {
        let start = *dir_offsets.get(d)? as usize;
        let end = *dir_offsets.get(d + 1)? as usize;
        let docs = dir_docs.get(start..end)?;
        let mut prev_name: Option<&[u8]> = None;
        for &doc_id in docs {
            let idx = doc_id as usize;
            let e = entries.get(idx)?;
            if e.parent_id as usize != d || seen[idx] {
                return None;
            }
            seen[idx] = true;
            let name = entry_name_bytes(e, unique_names, lower_arena, orig_arena)?;
            if let Some(p) = prev_name {
                if p >= name {
                    return None;
                }
            }
            prev_name = Some(name);
        }
    }
    if !seen.into_iter().all(|s| s) {
        return None;
    }

    // 6. dir_sorted_ids：id 在界内且按目录路径严格升序（dir_id_of 二分查找前提）。
    let mut prev_dir: Option<&[u8]> = None;
    for &id in dir_sorted_ids {
        let idx = id as usize;
        if idx >= dir_count {
            return None;
        }
        let start = *dir_str_offsets.get(idx)? as usize;
        let end = *dir_str_offsets.get(idx + 1)? as usize;
        let path = dir_arena.get(start..end)?;
        if let Some(p) = prev_dir {
            if p >= path {
                return None;
            }
        }
        prev_dir = Some(path);
    }

    Some(())
}

fn open_and_validate_ro(ro_path: PathBuf, expected_ro_id: u64) -> Option<ValidatedRo> {
    let guard = MmapGuard::open(ro_path).ok()?;
    let bytes = guard.as_bytes();
    if bytes.len() < RO_HEADER_LEN + RO_TRAILER_LEN {
        return None;
    }
    if &bytes[0..4] != RO_MAGIC {
        return None;
    }
    let ver = u32::from_le_bytes(bytes[4..8].try_into().ok()?);
    let endian = u32::from_le_bytes(bytes[8..12].try_into().ok()?);
    if ver != FORMAT_VERSION || endian != ENDIAN_TAG {
        return None;
    }
    let ro_id = u64::from_le_bytes(bytes[16..24].try_into().ok()?);
    if expected_ro_id != 0 && ro_id != expected_ro_id {
        return None;
    }
    let config_hash = u64::from_le_bytes(bytes[24..32].try_into().ok()?);
    let entry_count = u32::from_le_bytes(bytes[32..36].try_into().ok()?) as usize;
    let dir_count = u32::from_le_bytes(bytes[36..40].try_into().ok()?) as usize;
    let unique_count = u32::from_le_bytes(bytes[40..44].try_into().ok()?) as usize;

    // 校验尾部哨兵与总字节数（零全盘扫描）
    let t_start = bytes.len() - RO_TRAILER_LEN;
    if &bytes[t_start..t_start + 4] != RO_TRAILER_MAGIC {
        return None;
    }
    let t_ro_id = u64::from_le_bytes(bytes[t_start + 8..t_start + 16].try_into().ok()?);
    let t_total = u64::from_le_bytes(bytes[t_start + 16..t_start + 24].try_into().ok()?);
    if t_ro_id != ro_id || t_total as usize != bytes.len() {
        return None;
    }

    let mut table = [(0usize, 0usize); SECTION_COUNT];
    let mut prev_end = align8(RO_HEADER_LEN);
    for i in 0..SECTION_COUNT {
        let base = 48 + i * 16;
        let off = usize::try_from(u64::from_le_bytes(bytes[base..base + 8].try_into().ok()?)).ok()?;
        let len = usize::try_from(u64::from_le_bytes(bytes[base + 8..base + 16].try_into().ok()?)).ok()?;
        let end = off.checked_add(len)?;
        if off < prev_end || off % 8 != 0 || end > t_start {
            return None;
        }
        prev_end = align8(end);
        table[i] = (off, len);
    }

    let dir_arena = RoBytes::from_mapped(Arc::clone(&guard), table[0].0, table[0].1)?;
    let dir_str_offsets = RoSlice::<u32>::from_mapped(Arc::clone(&guard), table[1].0, table[1].1)?;
    let dir_sorted_ids = RoSlice::<u32>::from_mapped(Arc::clone(&guard), table[2].0, table[2].1)?;
    let dir_offsets = RoSlice::<u32>::from_mapped(Arc::clone(&guard), table[3].0, table[3].1)?;
    let dir_docs = RoSlice::<u32>::from_mapped(Arc::clone(&guard), table[4].0, table[4].1)?;
    let unique_names = RoSlice::<UniqueName>::from_mapped(Arc::clone(&guard), table[5].0, table[5].1)?;
    let lower_arena = RoBytes::from_mapped(Arc::clone(&guard), table[6].0, table[6].1)?;
    let orig_arena = RoBytes::from_mapped(Arc::clone(&guard), table[7].0, table[7].1)?;
    let pinyin_arena = RoBytes::from_mapped(Arc::clone(&guard), table[8].0, table[8].1)?;
    let entries = RoSlice::<CompactEntry>::from_mapped(Arc::clone(&guard), table[9].0, table[9].1)?;

    // 关键结构计数与端点一致性校验（O(1)，防整数溢出）
    let dir_offsets_expected = dir_count.checked_add(1)?;
    if dir_str_offsets.len() != dir_offsets_expected
        || dir_sorted_ids.len() != dir_count
        || dir_offsets.len() != dir_offsets_expected
        || dir_docs.len() != entry_count
        || unique_names.len() != unique_count
        || entries.len() != entry_count
    {
        return None;
    }
    if dir_str_offsets[0] != 0 || dir_str_offsets[dir_count] as usize != dir_arena.len() {
        return None;
    }
    if dir_offsets[0] != 0 || dir_offsets[dir_count] as usize != entry_count {
        return None;
    }

    // O(N) 全量结构 / 引用 / UTF-8 校验：损坏的中间字节必须整份拒绝，绝不进入只读映射访问路径。
    validate_ro_sections(
        entry_count,
        dir_count,
        dir_arena.as_slice(),
        dir_str_offsets.as_slice(),
        dir_sorted_ids.as_slice(),
        dir_offsets.as_slice(),
        dir_docs.as_slice(),
        unique_names.as_slice(),
        lower_arena.as_slice(),
        orig_arena.as_slice(),
        pinyin_arena.as_slice(),
        entries.as_slice(),
    )?;

    Some(ValidatedRo {
        guard,
        ro_id,
        config_hash,
        entry_count,
        dir_count,
        dir_arena,
        dir_str_offsets,
        dir_sorted_ids,
        dir_offsets,
        dir_docs,
        unique_names,
        lower_arena,
        orig_arena,
        pinyin_arena,
        entries,
    })
}

fn open_mapped_ro(
    ro_path: PathBuf,
    ro_id: u64,
    dir_metas: Arc<Vec<DirMeta>>,
    metas: Arc<Vec<MetaCell>>,
    saved_at_sec: i64,
    config_matches: bool,
) -> Option<IndexStore> {
    let v = open_and_validate_ro(ro_path, ro_id)?;
    if dir_metas.len() != v.dir_count || metas.len() != v.entry_count {
        return None;
    }
    Some(IndexStore::from_mapped_v4(
        v.guard,
        v.ro_id,
        v.dir_arena,
        v.dir_str_offsets,
        v.dir_sorted_ids,
        v.dir_offsets,
        v.dir_docs,
        v.unique_names,
        v.lower_arena,
        v.orig_arena,
        v.pinyin_arena,
        v.entries,
        dir_metas,
        metas,
        saved_at_sec,
        config_matches,
    ))
}

fn read_meta_sidecar(
    meta_path: &Path,
    expected_ro_id: u64,
    expected_dirs: usize,
    expected_entries: usize,
) -> Option<(i64, Vec<DirMeta>, Vec<MetaCell>)> {
    let bytes = fs::read(meta_path).ok()?;
    let header_len = 32usize;
    let trailer_len = 12usize;
    let dir_bytes = expected_dirs.checked_mul(16)?;
    let entry_bytes = expected_entries.checked_mul(13)?;
    let total = header_len
        .checked_add(dir_bytes)?
        .checked_add(entry_bytes)?
        .checked_add(trailer_len)?;
    if bytes.len() != total || &bytes[0..4] != META_MAGIC {
        return None;
    }
    let ver = u32::from_le_bytes(bytes[4..8].try_into().ok()?);
    let ro_id = u64::from_le_bytes(bytes[8..16].try_into().ok()?);
    let saved_at_sec = i64::from_le_bytes(bytes[16..24].try_into().ok()?);
    let dir_count = u32::from_le_bytes(bytes[24..28].try_into().ok()?) as usize;
    let entry_count = u32::from_le_bytes(bytes[28..32].try_into().ok()?) as usize;
    if ver != FORMAT_VERSION
        || ro_id != expected_ro_id
        || dir_count != expected_dirs
        || entry_count != expected_entries
    {
        return None;
    }
    let t_start = total - trailer_len;
    if &bytes[t_start..t_start + 4] != META_TRAILER_MAGIC {
        return None;
    }
    let t_ro_id = u64::from_le_bytes(bytes[t_start + 4..t_start + 12].try_into().ok()?);
    if t_ro_id != expected_ro_id {
        return None;
    }

    let mut cur = header_len;
    let mut dir_metas = Vec::with_capacity(expected_dirs);
    for _ in 0..expected_dirs {
        let dm = i64::from_le_bytes(bytes[cur..cur + 8].try_into().ok()?);
        let dc = i64::from_le_bytes(bytes[cur + 8..cur + 16].try_into().ok()?);
        cur += 16;
        dir_metas.push(DirMeta::new(dm, dc));
    }

    let mut metas = Vec::with_capacity(expected_entries);
    for _ in 0..expected_entries {
        let size = u64::from_le_bytes(bytes[cur..cur + 8].try_into().ok()?);
        let mtime = u32::from_le_bytes(bytes[cur + 8..cur + 12].try_into().ok()?);
        let flags = bytes[cur + 12];
        cur += 13;
        metas.push(MetaCell::new_restored(
            size,
            i64::from(mtime),
            (flags & FLAG_EVER_VERIFIED) != 0,
        ));
    }
    Some((saved_at_sec, dir_metas, metas))
}

/// 清理历史 V3 快照、残留临时文件及非当前 `keep_ro_id` 的孤儿 `.ro` 文件。
///
/// 仅清理 SnapFind 自有命名空间：精确的旧版 `filesearch-index.snap`、`index.v4.*.ro`
/// 孤儿文件、[`is_owned_temp_name`] 识别的 `index.v4.*` 临时文件，以及
/// [`is_legacy_v3_temp_name`] 识别的 V3 残留临时文件 `filesearch-index.snap.*.tmp`。
/// 共享 cacheDir 中任何无关的 `.tmp` 文件（如 `other.tmp`、`x.tmp.bak`）都保持不动。
pub fn cleanup_stale_files(cache_dir: &Path, keep_ro_id: u64) {
    let dir = cache_dir_from(cache_dir);
    let _ = fs::remove_file(dir.join(SNAPSHOT_FILE));
    let keep_name = if keep_ro_id != 0 {
        Some(format!("{RO_PREFIX}{keep_ro_id}{RO_SUFFIX}"))
    } else {
        None
    };
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        // 只处理普通文件：不跟随符号链接，也不对目录误调用 remove_file。
        let Ok(file_type) = entry.file_type() else {
            continue;
        };
        if !file_type.is_file() {
            continue;
        }
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        let orphan_ro = name_str.starts_with(RO_PREFIX)
            && name_str.ends_with(RO_SUFFIX)
            && name_str.len() > RO_PREFIX.len() + RO_SUFFIX.len()
            && keep_name.as_deref() != Some(name_str);
        if orphan_ro || is_owned_temp_name(name_str) || is_legacy_v3_temp_name(name_str) {
            let _ = fs::remove_file(entry.path());
        }
    }
}

pub fn cleanup_stale_temps(snap_path: &Path) {
    let dir = cache_dir_from(snap_path);
    let keep = read_manifest(&manifest_path_for(dir))
        .map(|(id, _)| id)
        .unwrap_or(0);
    cleanup_stale_files(dir, keep);
}

/// 加载 V4 零拷贝 `mmap` 索引。
/// - 配置指纹匹配：零拷贝映射 `.ro`（< 5ms），加载 `.meta` 侧车（缺失时优雅降级为空元数据，仍立即可搜）。
/// - 配置指纹不匹配：按 `allow_on_mismatch` 过滤重建 `Owned` 索引。
pub fn load_filtered<F>(
    path: &Path,
    config_hash: u64,
    mut allow_on_mismatch: F,
) -> Option<Loaded>
where
    F: FnMut(&str) -> bool,
{
    let dir = cache_dir_from(path);
    let (ro_id, manifest_hash) = read_manifest(&manifest_path_for(dir))?;
    let v = open_and_validate_ro(ro_path_for(dir, ro_id), ro_id)?;

    let (saved_at_sec, dir_metas, metas) =
        match read_meta_sidecar(&meta_path_for(dir), ro_id, v.dir_count, v.entry_count) {
            Some(m) => m,
            None => (
                0,
                (0..v.dir_count).map(|_| DirMeta::new(0, 0)).collect(),
                (0..v.entry_count).map(|_| MetaCell::new(0, 0)).collect(),
            ),
        };

    let config_matches = manifest_hash == config_hash && v.config_hash == config_hash;
    let mapped_store = IndexStore::from_mapped_v4(
        v.guard,
        v.ro_id,
        v.dir_arena,
        v.dir_str_offsets,
        v.dir_sorted_ids,
        v.dir_offsets,
        v.dir_docs,
        v.unique_names,
        v.lower_arena,
        v.orig_arena,
        v.pinyin_arena,
        v.entries,
        Arc::new(dir_metas),
        Arc::new(metas),
        saved_at_sec,
        config_matches,
    );

    if config_matches {
        return Some(Loaded {
            store: mapped_store,
            config_matches: true,
        });
    }

    // 配置变更慢路径：从已映射只读段按 `allow_on_mismatch` 过滤重建。
    let mut builder = IndexBuilder::with_capacity(mapped_store.len());
    for d in 0..mapped_store.dir_count() {
        let dir_id = d as u32;
        let dir_str = mapped_store.dir_path(dir_id);
        let (dm, dc) = mapped_store.dir_meta(dir_id);
        let mut mapped_dir: Option<u32> = None;
        for &doc_id in mapped_store.docs_in_dir(dir_id) {
            let idx = doc_id as usize;
            let name = mapped_store.name(idx);
            let full = join_dir_name(dir_str, name);
            if !allow_on_mismatch(&full) {
                continue;
            }
            let pid = *mapped_dir.get_or_insert_with(|| {
                let id = builder.intern_dir(dir_str);
                builder.set_dir_meta(id, dm, dc);
                id
            });
            let cell = &mapped_store.metas[idx];
            let (size, mtime) = cell.load();
            builder.push_in_dir_restored(
                pid,
                name,
                mapped_store.kind(idx),
                size,
                mtime,
                cell.is_ever_verified(),
            );
        }
    }
    let mut store = builder.finish();
    store.saved_at_sec = saved_at_sec;
    store.config_matches_snapshot = false;
    Some(Loaded {
        store,
        config_matches: false,
    })
}

#[allow(dead_code)]
pub fn load(path: &Path, config_hash: u64) -> Option<Loaded> {
    load_filtered(path, config_hash, |_| true)
}

#[cfg(test)]
pub fn crc32_for_bench(data: &[u8]) -> u32 {
    crc32fast::hash(data)
}

/// 对扫描配置（根目录 + 排除名 + 排除路径）计算稳定 64-bit FNV-1a 指纹。
pub fn config_hash(roots: &[String], exclude_names: &[String], exclude_paths: &[String]) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    let feed = |h: &mut u64, bytes: &[u8]| {
        for &b in bytes {
            *h ^= u64::from(b);
            *h = h.wrapping_mul(0x0000_0100_0000_01b3);
        }
        *h ^= 0xff;
        *h = h.wrapping_mul(0x0000_0100_0000_01b3);
    };
    let mut r = roots.to_vec();
    r.sort();
    for s in &r {
        feed(&mut h, s.as_bytes());
    }
    feed(&mut h, b"|names|");
    let mut n = exclude_names.to_vec();
    n.sort();
    for s in &n {
        feed(&mut h, s.as_bytes());
    }
    feed(&mut h, b"|paths|");
    let mut p = exclude_paths.to_vec();
    p.sort();
    for s in &p {
        feed(&mut h, s.as_bytes());
    }
    h
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::file_kind::{KIND_DOCUMENT, KIND_FOLDER, KIND_IMAGE};

    fn tmp_dir(tag: &str) -> PathBuf {
        let dir = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("target/test-tmp")
            .join(format!("v4_{tag}_{}", alloc_ro_id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn v4_roundtrip_and_zero_copy_heap_reduction() {
        let dir = tmp_dir("roundtrip");
        let mut b = IndexBuilder::with_capacity(16);
        let d1 = b.intern_dir("/storage/Users/currentUser/Documents");
        b.set_dir_meta(d1, 1700_000_100, 1700_000_200);
        b.push_in_dir_restored(d1, "年度报告.pdf", KIND_DOCUMENT, 4096, 1700_000_050, true);
        b.push_in_dir_restored(d1, "README.md", KIND_DOCUMENT, 128, 1700_000_060, false);
        let d2 = b.intern_dir("/storage/Users/currentUser/Desktop");
        b.set_dir_meta(d2, 1700_000_300, 1700_000_400);
        b.push_in_dir_restored(d2, "银行流水.png", KIND_IMAGE, 8192, 1700_000_070, true);
        b.push_in_dir_restored(d2, "Projects", KIND_FOLDER, 0, 1700_000_080, true);

        let owned = b.finish();
        let owned_heap = owned.approx_heap_bytes();
        let cfg = config_hash(&["/storage/Users/currentUser".into()], &[], &[]);

        let swapped = save_v4_ro_and_meta(&dir, &owned, cfg, 1700_000_999)
            .unwrap()
            .expect("首次落盘必须返回 Mapped 实例");
        assert!(swapped.is_mapped());
        assert!(
            swapped.approx_heap_bytes() < owned_heap,
            "Mapped 堆占用({}) 必须严格低于 Owned({})",
            swapped.approx_heap_bytes(),
            owned_heap
        );

        // 并发校准写回验证：修改 owned.metas 应立即可见于 swapped.metas（共享同一 Arc）
        owned.metas[0].store(9999, 1700_001_000, 3);
        assert_eq!(swapped.metas[0].load(), (9999, 1700_001_000));

        // 冷启动重新映射验证
        let loaded = load(&dir, cfg).expect("V4 加载必须成功");
        assert!(loaded.config_matches);
        assert!(loaded.store.is_mapped());
        assert_eq!(loaded.store.len(), 4);
        assert_eq!(loaded.store.dir_count(), 2);
        assert_eq!(
            loaded.store.dir_id_of("/storage/Users/currentUser/Documents"),
            Some(d1)
        );
        let idx = loaded
            .store
            .find_by_path("/storage/Users/currentUser/Documents/年度报告.pdf")
            .expect("必须按路径找到中文文件");
        assert_eq!(loaded.store.metas[idx].load(), (4096, 1700_000_050));
        assert!(loaded.store.metas[idx].is_ever_verified());
        assert_eq!(loaded.store.dir_meta(d1), (1700_000_100, 1700_000_200));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn v4_corruption_and_missing_meta_degrade_safely() {
        let dir = tmp_dir("corrupt");
        let mut b = IndexBuilder::with_capacity(16);
        b.push_path("/a/b.txt", KIND_DOCUMENT, 100, 200);
        let store = b.finish();
        let cfg = config_hash(&["/a".into()], &[], &[]);
        let swapped = save_v4_ro_and_meta(&dir, &store, cfg, 500)
            .unwrap()
            .unwrap();
        let ro_id = swapped.ro_id();
        drop(swapped);

        // 1. 删除 .meta 侧车：仍应零拷贝加载 .ro，仅元数据归零
        fs::remove_file(meta_path_for(&dir)).unwrap();
        let loaded = load(&dir, cfg).expect("缺失 .meta 时仍应复用 .ro 立即可搜");
        assert_eq!(loaded.store.len(), 1);
        assert_eq!(loaded.store.metas[0].load(), (0, 0));
        drop(loaded);

        // 2. 截断 .ro 文件：安全返回 None，绝不 panic
        let ro_p = ro_path_for(&dir, ro_id);
        let raw = fs::read(&ro_p).unwrap();
        fs::write(&ro_p, &raw[..raw.len() - 10]).unwrap();
        assert!(load(&dir, cfg).is_none());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn v4_delayed_delete_keeps_old_reader_safe() {
        let dir = tmp_dir("delayed_drop");
        let mut b = IndexBuilder::with_capacity(16);
        b.push_path("/a/one.txt", KIND_DOCUMENT, 10, 20);
        let s1 = b.finish();
        let cfg = config_hash(&["/a".into()], &[], &[]);
        let m1 = save_v4_ro_and_meta(&dir, &s1, cfg, 100).unwrap().unwrap();
        let old_path = ro_path_for(&dir, m1.ro_id());
        assert!(old_path.exists());

        // 标记延迟删除：在途读者仍持有 m1 时文件还在且可读
        m1.mmap_guard().unwrap().mark_delete_on_drop();
        assert!(old_path.exists());
        assert_eq!(m1.name(0), "one.txt");

        // 最后一个引用 Drop 后自动从磁盘移除
        drop(m1);
        assert!(!old_path.exists());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn v4_config_mismatch_filters_entries() {
        let dir = tmp_dir("mismatch");
        let mut b = IndexBuilder::with_capacity(16);
        b.push_path("/keep/a.txt", KIND_DOCUMENT, 10, 20);
        b.push_path("/drop/b.txt", KIND_DOCUMENT, 30, 40);
        let s = b.finish();
        let cfg1 = config_hash(&["/keep".into(), "/drop".into()], &[], &[]);
        let cfg2 = config_hash(&["/keep".into()], &[], &[]);
        save(&dir, &s, cfg1, 100).unwrap();

        let loaded = load_filtered(&dir, cfg2, |p| p.starts_with("/keep/")).unwrap();
        assert!(!loaded.config_matches);
        assert_eq!(loaded.store.len(), 1);
        assert_eq!(loaded.store.name(0), "a.txt");

        let _ = fs::remove_dir_all(&dir);
    }

    fn read_u32_le(bytes: &[u8], pos: usize) -> u32 {
        u32::from_le_bytes(bytes[pos..pos + 4].try_into().unwrap())
    }

    fn write_u32_le(bytes: &mut [u8], pos: usize, v: u32) {
        bytes[pos..pos + 4].copy_from_slice(&v.to_le_bytes());
    }

    /// 解析 `.ro` 头部 10 段 `(offset, len)` 表。
    fn ro_table(bytes: &[u8]) -> [(usize, usize); SECTION_COUNT] {
        let mut table = [(0usize, 0usize); SECTION_COUNT];
        for (i, slot) in table.iter_mut().enumerate() {
            let base = 48 + i * 16;
            let off = u64::from_le_bytes(bytes[base..base + 8].try_into().unwrap()) as usize;
            let len =
                u64::from_le_bytes(bytes[base + 8..base + 16].try_into().unwrap()) as usize;
            *slot = (off, len);
        }
        table
    }

    /// 含中文（拼音/边界位图）、大写原名（orig_arena）、多目录与文件夹的测试索引。
    fn rich_store() -> IndexStore {
        let mut b = IndexBuilder::with_capacity(32);
        let d1 = b.intern_dir("/rootA/Documents");
        b.set_dir_meta(d1, 1700_000_100, 1700_000_200);
        b.push_in_dir_restored(d1, "年度报告.pdf", KIND_DOCUMENT, 4096, 1700_000_050, true);
        b.push_in_dir_restored(d1, "AnnualReport.pdf", KIND_DOCUMENT, 2048, 1700_000_060, false);
        b.push_in_dir_restored(d1, "lower.txt", KIND_DOCUMENT, 128, 1700_000_070, true);
        let d2 = b.intern_dir("/rootA/Desktop");
        b.push_in_dir_restored(d2, "银行流水.png", KIND_IMAGE, 8192, 1700_000_080, true);
        let d3 = b.intern_dir("/rootA/Desktop/Projects");
        b.push_in_dir_restored(d3, "SubFolder", KIND_FOLDER, 0, 1700_000_090, true);
        b.finish()
    }

    fn save_rich(dir: &Path, cfg: u64) -> (Vec<u8>, PathBuf, u64) {
        let store = rich_store();
        let mapped = save_v4_ro_and_meta(dir, &store, cfg, 1700_000_999)
            .unwrap()
            .expect("首次落盘返回 Mapped");
        let ro_id = mapped.ro_id();
        drop(mapped);
        let ro_path = ro_path_for(dir, ro_id);
        let bytes = fs::read(&ro_path).unwrap();
        (bytes, ro_path, ro_id)
    }

    #[test]
    fn v4_rejects_corrupted_internal_references_and_non_utf8() {
        let dir = tmp_dir("validate_refs");
        let cfg = config_hash(&["/rootA".into()], &[], &[]);
        let (orig, ro_path, _) = save_rich(&dir, cfg);
        let table = ro_table(&orig);
        assert!(load(&dir, cfg).is_some(), "unmodified fixture must load");

        // 布局常量：10 段顺序见 `write_ro_file`。
        const DIR_ARENA: usize = 0;
        const DIR_STR_OFFSETS: usize = 1;
        const DIR_SORTED_IDS: usize = 2;
        const DIR_OFFSETS: usize = 3;
        const DIR_DOCS: usize = 4;
        const UNIQUE_NAMES: usize = 5;
        const LOWER_ARENA: usize = 6;
        const ORIG_ARENA: usize = 7;
        const PINYIN_ARENA: usize = 8;
        const ENTRIES: usize = 9;
        let (dir_count, entry_count, unique_count) = (3usize, 5usize, 5usize);

        let assert_rejected = |tag: &str, mutate: &dyn Fn(&mut Vec<u8>)| {
            let mut bytes = orig.clone();
            mutate(&mut bytes);
            fs::write(&ro_path, &bytes).unwrap();
            assert!(
                load(&dir, cfg).is_none(),
                "corruption case '{tag}' must be rejected (no panic / no invalid &str)"
            );
        };

        // 1. 目录字符串偏移：越界 / 非单调 / 未覆盖 arena 尾部。
        let dir_offs: Vec<u32> = (0..=dir_count)
            .map(|i| read_u32_le(&orig, table[DIR_STR_OFFSETS].0 + i * 4))
            .collect();
        assert_rejected("dir_str_offsets out of arena", &|b| {
            write_u32_le(b, table[DIR_STR_OFFSETS].0 + 4, 0xFFFF_FFF0);
        });
        assert_rejected("dir_str_offsets non-monotonic (swap)", &|b| {
            write_u32_le(b, table[DIR_STR_OFFSETS].0 + 4, dir_offs[2]);
            write_u32_le(b, table[DIR_STR_OFFSETS].0 + 8, dir_offs[1]);
        });
        assert_rejected("dir_str_offsets last != arena len", &|b| {
            write_u32_le(
                b,
                table[DIR_STR_OFFSETS].0 + dir_count * 4,
                dir_offs[dir_count].saturating_sub(1),
            );
        });

        // 2. dir_offsets：越界、非单调、尾不等于 entry_count。
        let doc_offs: Vec<u32> = (0..=dir_count)
            .map(|i| read_u32_le(&orig, table[DIR_OFFSETS].0 + i * 4))
            .collect();
        assert_rejected("dir_offsets out of range", &|b| {
            write_u32_le(b, table[DIR_OFFSETS].0 + 4, entry_count as u32 + 7);
        });
        assert_rejected("dir_offsets non-monotonic (swap)", &|b| {
            write_u32_le(b, table[DIR_OFFSETS].0 + 4, doc_offs[2]);
            write_u32_le(b, table[DIR_OFFSETS].0 + 8, doc_offs[1]);
        });
        assert_rejected("dir_offsets last != entry_count", &|b| {
            write_u32_le(
                b,
                table[DIR_OFFSETS].0 + dir_count * 4,
                entry_count as u32 - 1,
            );
        });

        // 3. dir_docs：doc_id 越界 / 重复（非排列）/ parent 不匹配 / 目录内未排序。
        let docs_base = table[DIR_DOCS].0;
        assert_rejected("dir_docs doc_id out of range", &|b| {
            write_u32_le(b, docs_base, entry_count as u32 + 3);
        });
        assert_rejected("dir_docs duplicate doc id", &|b| {
            let first = read_u32_le(b, docs_base);
            write_u32_le(b, docs_base + 4, first);
        });
        assert_rejected("dir_docs parent mismatch", &|b| {
            // 把 dir0 的首个 doc 换成属于 dir1 的 doc。
            let other = read_u32_le(b, docs_base + doc_offs[1] as usize * 4);
            write_u32_le(b, docs_base, other);
        });
        assert_rejected("dir_docs unsorted within dir", &|b| {
            let a = read_u32_le(b, docs_base);
            let c = read_u32_le(b, docs_base + 4);
            write_u32_le(b, docs_base, c);
            write_u32_le(b, docs_base + 4, a);
        });

        // 4. dir_sorted_ids：越界 id / 未按路径升序 / 重复。
        let sorted_base = table[DIR_SORTED_IDS].0;
        assert_rejected("dir_sorted_ids id out of range", &|b| {
            write_u32_le(b, sorted_base, dir_count as u32 + 1);
        });
        assert_rejected("dir_sorted_ids unsorted", &|b| {
            let a = read_u32_le(b, sorted_base);
            let c = read_u32_le(b, sorted_base + 4);
            write_u32_le(b, sorted_base, c);
            write_u32_le(b, sorted_base + 4, a);
        });
        assert_rejected("dir_sorted_ids duplicate", &|b| {
            let a = read_u32_le(b, sorted_base);
            write_u32_le(b, sorted_base + 4, a);
        });

        // 5. unique_names：lower 区间越界 / 拼音块越界 / 拼音文本非法 UTF-8 / 边界位图损坏。
        let uniq_base = table[UNIQUE_NAMES].0;
        assert_rejected("unique lower_off out of arena", &|b| {
            write_u32_le(b, uniq_base, 0xFFFF_FFF0);
        });
        assert_rejected("unique name_len exceeds arena", &|b| {
            b[uniq_base + 12..uniq_base + 14].copy_from_slice(&u16::MAX.to_le_bytes());
        });
        let pinyin_off = read_u32_le(&orig, uniq_base + 8);
        assert!(pinyin_off != u32::MAX, "fixture 年度报告 must have pinyin");
        assert_rejected("unique pinyin_off out of arena", &|b| {
            write_u32_le(b, uniq_base + 8, table[PINYIN_ARENA].1 as u32 + 2);
        });
        let py_base = table[PINYIN_ARENA].0 + pinyin_off as usize;
        assert_rejected("pinyin text invalid utf8", &|b| {
            b[py_base + 7] = 0xFF;
        });
        assert_rejected("pinyin length exceeds block", &|b| {
            b[py_base + 5..py_base + 7].copy_from_slice(&u16::MAX.to_le_bytes());
        });
        assert_rejected("pinyin boundary bitmap corrupted (start lost)", &|b| {
            // 第一组拼写：text 起点 +7，位图紧跟 text 之后。
            let first_len =
                u16::from_le_bytes([orig[py_base + 5], orig[py_base + 6]]) as usize;
            let bmap_at = py_base + 7 + first_len;
            b[bmap_at] = 0;
        });

        // 6. entries：name_id / parent_id 越界、orig_off 越界、name_len 不一致。
        let entries_base = table[ENTRIES].0;
        assert_rejected("entry name_id out of range", &|b| {
            write_u32_le(b, entries_base + 4, unique_count as u32 + 1);
        });
        assert_rejected("entry parent_id out of range", &|b| {
            write_u32_le(b, entries_base, dir_count as u32 + 2);
        });
        assert_rejected("entry name_len mismatch", &|b| {
            b[entries_base + 12..entries_base + 14].copy_from_slice(&u16::MAX.to_le_bytes());
        });
        // entries[1] = AnnualReport.pdf（orig_off != u32::MAX）
        let entry_stride = 16usize;
        let orig_off = read_u32_le(&orig, entries_base + entry_stride + 8);
        assert!(orig_off != u32::MAX, "fixture AnnualReport must live in orig_arena");
        assert_rejected("entry orig_off out of arena", &|b| {
            write_u32_le(
                b,
                entries_base + entry_stride + 8,
                table[ORIG_ARENA].1 as u32 + 4,
            );
        });

        // 7. 三大字节 arena 的非法 UTF-8（中间字节损坏）。
        assert_rejected("dir_arena invalid utf8", &|b| {
            b[table[DIR_ARENA].0] = 0xFF;
        });
        let lower_off_of_first = read_u32_le(&orig, uniq_base);
        assert_rejected("lower_arena invalid utf8", &|b| {
            b[table[LOWER_ARENA].0 + lower_off_of_first as usize] = 0xFF;
        });
        assert_rejected("orig_arena invalid utf8", &|b| {
            b[table[ORIG_ARENA].0 + orig_off as usize] = 0xFF;
        });

        // 原始数据未被永久破坏时仍可正常加载（确保上述拒绝来自变异而非保存本身）。
        fs::write(&ro_path, &orig).unwrap();
        assert!(load(&dir, cfg).is_some());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn v4_middle_byte_sweep_never_panics_or_exposes_invalid_utf8() {
        let dir = tmp_dir("fuzz_mid");
        let cfg = config_hash(&["/rootA".into()], &[], &[]);
        let (orig, ro_path, _) = save_rich(&dir, cfg);

        // 遍历三段数据区与各结构段：把采样字节取反后尝试加载。要么被结构校验拒绝，
        // 要么仍是自洽可安全访问的索引；任何越界/panic/非法 &str 都会使测试失败。
        let table = ro_table(&orig);
        let mut positions: Vec<usize> = Vec::new();
        for (off, len) in table {
            let mut p = off;
            while p < off + len {
                positions.push(p);
                p += 1;
            }
        }
        let mut accepted = 0usize;
        for pos in positions {
            let mut bytes = orig.clone();
            bytes[pos] ^= 0xFF;
            fs::write(&ro_path, &bytes).unwrap();
            if let Some(loaded) = load(&dir, cfg) {
                accepted += 1;
                let s = &loaded.store;
                for d in 0..s.dir_count() {
                    let _ = s.dir_path(d as u32);
                    let _ = s.docs_in_dir(d as u32);
                }
                for i in 0..s.len() {
                    let _ = s.name(i);
                    let _ = s.name_lower(i);
                    let _ = s.kind(i);
                    let _ = s.full_path(i);
                    if let Some(e) = s.entries.get(i) {
                        for sp in s.unique_name_spellings(e.name_id) {
                            assert!(std::str::from_utf8(sp.text.as_bytes()).is_ok());
                        }
                    }
                }
                let _ = s.find_by_path("/rootA/Documents/AnnualReport.pdf");
                // 通过校验的索引必须仍可跑完一次查询。
                let _ = crate::query::search(
                    s,
                    0,
                    "report",
                    crate::file_kind::KIND_ALL,
                    10,
                    crate::query::SortSpec::new(crate::query::SortField::Name, true),
                    &[],
                );
            }
        }
        // 只读映射中被校验的语义字段（counts/offsets/引用/UTF-8）几乎全部不可任意变异；
        // 允许极少数无安全影响的字节（如 padding/char_mask/unused arena 尾部）通过。
        assert!(
            accepted < positions_len(table),
            "expected corruption to be rejected, accepted={accepted}"
        );
        fs::write(&ro_path, &orig).unwrap();
        assert!(load(&dir, cfg).is_some());
        let _ = fs::remove_dir_all(&dir);
    }

    fn positions_len(table: [(usize, usize); SECTION_COUNT]) -> usize {
        table.iter().map(|(_, len)| *len).sum()
    }

    #[test]
    fn v4_pinyin_boundaries_survive_mmap_roundtrip() {
        let dir = tmp_dir("pinyin_roundtrip");
        let mut b = IndexBuilder::with_capacity(8);
        b.push_path("/docs/年度报告.docx", KIND_DOCUMENT, 10, 100);
        b.push_path("/docs/着陆.txt", KIND_DOCUMENT, 10, 100);
        b.push_path("/docs/长沙.txt", KIND_DOCUMENT, 10, 100);
        let s = b.finish();
        let cfg = config_hash(&["/docs".into()], &[], &[]);
        let mapped = save_v4_ro_and_meta(&dir, &s, cfg, 100).unwrap().unwrap();
        let ro_id = mapped.ro_id();
        drop(mapped);
        let _ = ro_id;
        let loaded = load(&dir, cfg).expect("valid pinyin arena must load");
        let spec = crate::query::SortSpec::new(crate::query::SortField::Relevance, false);
        let r = crate::query::search(
            &loaded.store,
            0,
            "zhuolu",
            crate::file_kind::KIND_ALL,
            10,
            spec,
            &[],
        );
        assert_eq!(r.hits.len(), 1);
        assert_eq!(r.hits[0].name, "着陆.txt");
        assert!(!r.hits[0].ranges.is_empty(), "mmap 重载后 zhuolu 仍须高亮");
        let r_neg = crate::query::search(
            &loaded.store,
            0,
            "hang",
            crate::file_kind::KIND_ALL,
            10,
            spec,
            &[],
        );
        assert!(
            !r_neg.hits.iter().any(|h| h.name == "长沙.txt"),
            "音节边界位图必须随 .ro 持久化，hang 不得命中长沙"
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn cleanup_only_removes_snapfind_owned_files() {
        let dir = tmp_dir("cleanup");
        let unrelated = [
            "other.tmp",
            "x.tmp.bak",
            "data.tmp.1.2",
            "notes.txt",
            "other.index.v4.tmp",
            "filesearch-index.snap.bak",
            "filesearch-index.snap.tmp",
            "other-filesearch-index.snap.1.2.3.tmp",
        ];
        for name in unrelated {
            fs::write(dir.join(name), b"keep").unwrap();
        }
        // 名字像临时文件的目录及其内部文件也绝不能被清理误删。
        fs::create_dir_all(dir.join("other.tmp.dir")).unwrap();
        fs::write(dir.join("other.tmp.dir/inner.tmp"), b"keep").unwrap();
        // 旧版 V3 临时名形态的目录同样受“仅普通文件”守卫保护，绝不递归删除。
        fs::create_dir_all(dir.join("filesearch-index.snap.123.456.789.tmp")).unwrap();
        fs::write(dir.join("filesearch-index.snap.123.456.789.tmp/inner.tmp"), b"keep").unwrap();

        fs::write(dir.join("index.v4.42.ro"), b"keep").unwrap();
        fs::write(dir.join("index.v4.7.ro"), b"orphan").unwrap();
        let owned = [
            "index.v4.meta.tmp.1.2",
            "index.v4.manifest.tmp.1.2",
            "index.v4.99.ro.tmp.1.2",
            "index.v4.tmp.1.2",
            "index.v4.99.tmp.1.2",
            "index.v4.999.tmp",
            "index.v4.notes.tmp.bak",
            "index.v4.foo.tmp.1.2",
            "filesearch-index.snap.1234.5678.123456789.tmp",
            "filesearch-index.snap.1.2.3.tmp",
            SNAPSHOT_FILE,
        ];
        for name in owned {
            fs::write(dir.join(name), b"owned").unwrap();
        }

        cleanup_stale_files(&dir, 42);
        assert!(dir.join("index.v4.42.ro").exists(), "current ro must be kept");
        assert!(!dir.join("index.v4.7.ro").exists(), "orphan ro removed");
        for name in owned {
            assert!(!dir.join(name).exists(), "{name} should be cleaned");
        }
        for name in unrelated {
            assert!(dir.join(name).exists(), "unrelated {name} must survive cleanup");
        }
        assert!(dir.join("other.tmp.dir/inner.tmp").exists());
        assert!(dir.join("filesearch-index.snap.123.456.789.tmp/inner.tmp").exists());

        // 清理不应触碰共享 cacheDir 中其它模块的任意 .tmp 文件（保存后再次清理亦同）。
        let cfg = config_hash(&["/rootA".into()], &[], &[]);
        let mapped = save_v4_ro_and_meta(&dir, &rich_store(), cfg, 100).unwrap().unwrap();
        let keep_id = mapped.ro_id();
        drop(mapped);
        cleanup_stale_temps(&dir.join(SNAPSHOT_FILE));
        for name in unrelated {
            assert!(dir.join(name).exists(), "unrelated {name} must survive write+cleanup");
        }
        assert!(dir.join(format!("index.v4.{keep_id}.ro")).exists());
        assert!(load(&dir, cfg).is_some());

        cleanup_stale_files(&dir, 0);
        assert!(!dir.join(format!("index.v4.{keep_id}.ro")).exists());
        for name in unrelated {
            assert!(dir.join(name).exists(), "unrelated {name} must survive cleanup(0)");
        }
        let _ = fs::remove_dir_all(&dir);
    }
}
