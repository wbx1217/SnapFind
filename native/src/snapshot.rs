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

fn write_atomic_file<F>(target: &Path, write_fn: F) -> io::Result<()>
where
    F: FnOnce(&mut BufWriter<File>) -> io::Result<()>,
{
    if let Some(parent) = target.parent() {
        fs::create_dir_all(parent)?;
    }
    let tmp = target.with_extension(format!(
        "tmp.{}.{}",
        std::process::id(),
        alloc_ro_id()
    ));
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
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if name_str.contains(".tmp.")
            || name_str.ends_with(".tmp")
            || (name_str.starts_with(RO_PREFIX)
                && name_str.ends_with(RO_SUFFIX)
                && keep_name.as_deref() != Some(name_str))
        {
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
}
