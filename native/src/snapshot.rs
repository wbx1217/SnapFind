//! 索引快照 V3：目录分组 + 目录 `(mtime, ctime)` + 预构建 `UniqueName`/拼音池零重建落盘。
//!
//! 相比 V2 的质变：
//! 1. 落盘按内存 `IndexStore` 目录表顺序线性写出，彻底消除百万级 `full_path()` 分配与 `O(N log N)` 排序；
//! 2. 持久化每个目录的 `(dir_mtime, dir_ctime)` 与每条文件的 `ever_verified` 位，支撑 `plocate` 级二次启动双剪枝；
//! 3. `config_matches == true` 时冷启动直接反序列化 `UniqueName` 与拼音 arena，零哈希去重、零拼音重算。

use crate::model::{
    join_dir_name, CompactEntry, DirMeta, IndexBuilder, IndexStore, MetaCell, UniqueName,
};
use std::fs;
use std::io::Write;
use std::path::Path;

const MAGIC: &[u8; 4] = b"FSSR";
/// 格式版本 3：目录分组 + 目录时间戳 + 预构建唯一名/拼音池。
const VERSION: u16 = 3;
const HEADER_SIZE: usize = 28;
const FOOTER_SIZE: usize = 8;
/// 单条定长记录字节数（`name_id(4) + orig_off(4) + name_len(2) + kind(1) + flags(1) + size(8) + mtime(8)`）。
const ENTRY_FIXED: usize = 28;
/// 单个 `UniqueName` 序列化字节数（`lower_off(4) + char_mask(4) + pinyin_off(4) + name_len(2)`）。
const UNIQUE_FIXED: usize = 14;
/// 单个目录头定长字节数（`mtime(8) + ctime(8) + prefix_len(2) + suffix_len(2)`）。
const DIR_FIXED: usize = 20;
const FLAG_EVER_VERIFIED: u8 = 1 << 0;

/// 快照文件名。放在应用沙箱的 cache 目录（ext4/f2fs），不能放 hmdfs。
pub const SNAPSHOT_FILE: &str = "filesearch-index.snap";

/// 加载结果：直接构建成紧凑 `IndexStore`，消除中间 `Vec<RawEntry>` 的几十万次 `String` 分配。
pub struct Loaded {
    pub store: IndexStore,
    /// 与当前配置算出的 hash 是否一致。不一致**不丢弃**——按调用方谓词过滤后恢复，
    /// 比「丢快照 + 全量重建」体验好得多。
    pub config_matches: bool,
}

/// 把索引写成 V3 快照（按目录分组线性写出，零百万级全路径拼接与排序）。
pub fn save(
    path: &Path,
    store: &IndexStore,
    config_hash: u64,
    saved_at_ms: i64,
) -> std::io::Result<()> {
    // 只对目录表排序（通常仅为文件总数的 1/15~1/20），使目录前缀压缩最大化，同时跳过超长目录路径。
    let mut valid_dirs: Vec<u32> = (0..store.dir_count() as u32)
        .filter(|&d| store.dir_path(d).len() <= u16::MAX as usize)
        .collect();
    let dropped_dirs = store.dir_count().saturating_sub(valid_dirs.len());
    valid_dirs.sort_unstable_by(|&a, &b| store.dir_path(a).cmp(store.dir_path(b)));

    let (lower_arena, orig_arena, pinyin_arena) = store.arenas();
    let mut written: u32 = 0;
    for &d in &valid_dirs {
        written = written.saturating_add(store.docs_in_dir(d).len() as u32);
    }

    let est_size = 16
        + valid_dirs.len() * (DIR_FIXED + 16)
        + store.unique_names.len() * UNIQUE_FIXED
        + lower_arena.len()
        + orig_arena.len()
        + pinyin_arena.len()
        + (written as usize) * ENTRY_FIXED;
    let mut payload: Vec<u8> = Vec::with_capacity(est_size);

    // 1. 目录表（前缀压缩 + dir_mtime/dir_ctime）
    payload.extend_from_slice(&(valid_dirs.len() as u32).to_le_bytes());
    let mut prev_dir = "";
    for &d in &valid_dirs {
        let dir_path = store.dir_path(d);
        let (dm, dc) = store.dir_meta(d);
        let shared = shared_prefix(prev_dir, dir_path);
        let suffix = &dir_path.as_bytes()[shared..];
        payload.extend_from_slice(&dm.to_le_bytes());
        payload.extend_from_slice(&dc.to_le_bytes());
        payload.extend_from_slice(&(shared as u16).to_le_bytes());
        payload.extend_from_slice(&(suffix.len() as u16).to_le_bytes());
        payload.extend_from_slice(suffix);
        prev_dir = dir_path;
    }

    // 2. 预构建 UniqueName 与三大只读 arena（冷启动免重算拼音与哈希去重）
    payload.extend_from_slice(&(store.unique_names.len() as u32).to_le_bytes());
    for u in &store.unique_names {
        payload.extend_from_slice(&u.lower_off.to_le_bytes());
        payload.extend_from_slice(&u.char_mask.to_le_bytes());
        payload.extend_from_slice(&u.pinyin_off.to_le_bytes());
        payload.extend_from_slice(&u.name_len.to_le_bytes());
    }
    payload.extend_from_slice(&(lower_arena.len() as u32).to_le_bytes());
    payload.extend_from_slice(lower_arena);
    payload.extend_from_slice(&(orig_arena.len() as u32).to_le_bytes());
    payload.extend_from_slice(orig_arena);
    payload.extend_from_slice(&(pinyin_arena.len() as u32).to_le_bytes());
    payload.extend_from_slice(pinyin_arena);

    // 3. 按目录顺序线性写出 CSR 条目（保持各目录内文件名有序，加载零重排）
    for &d in &valid_dirs {
        let docs = store.docs_in_dir(d);
        payload.extend_from_slice(&(docs.len() as u32).to_le_bytes());
        for &doc_id in docs {
            let idx = doc_id as usize;
            let e = &store.entries[idx];
            let cell = &store.metas[idx];
            let (size, mtime) = cell.load();
            let flags = if cell.is_ever_verified() {
                FLAG_EVER_VERIFIED
            } else {
                0
            };
            payload.extend_from_slice(&e.name_id.to_le_bytes());
            payload.extend_from_slice(&e.orig_off.to_le_bytes());
            payload.extend_from_slice(&e.name_len.to_le_bytes());
            payload.push(e.kind);
            payload.push(flags);
            payload.extend_from_slice(&size.to_le_bytes());
            payload.extend_from_slice(&mtime.to_le_bytes());
        }
    }

    if dropped_dirs > 0 {
        crate::log_warn!(
            "snapshot save dropped {} dirs with path > 65535 bytes",
            dropped_dirs
        );
    }

    let crc = crc32(&payload);
    let count = written;
    // 头部 CRC：覆盖 magic/version/flags/count/saved_at，防止头部单 bit 翻转。
    // payload 的 CRC 单独存，两者一起保证「任一处损坏都能被发现」。
    let header_crc = {
        let mut head = Vec::with_capacity(20);
        head.extend_from_slice(MAGIC);
        head.extend_from_slice(&VERSION.to_le_bytes());
        head.extend_from_slice(&0u16.to_le_bytes());
        head.extend_from_slice(&count.to_le_bytes());
        head.extend_from_slice(&saved_at_ms.to_le_bytes());
        crc32(&head)
    };

    // 原子写：先写 .tmp，再 rename 覆盖。rename 在同一个文件系统内是原子的，
    // 因此任何时刻磁盘上要么是完整旧快照，要么是完整新快照，不会有半个文件。
    //
    // tmp 名带 pid + 线程 id + 纳秒：两个并发保存线程若用同一个 tmp，
    // 后者的 fd 可能正指向已被前者 rename 出去的 inode（即 live 的 snap 文件），
    // 继续往里写就会把刚发布的快照写坏。
    let unique = format!(
        "snap.{}.{:?}.{}.tmp",
        std::process::id(),
        std::thread::current().id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0)
    );
    let tmp = path.with_extension(unique);
    let write_res: std::io::Result<()> = (|| {
        let file = fs::File::create(&tmp)?;
        let mut w = std::io::BufWriter::with_capacity(256 * 1024, file);
        w.write_all(MAGIC)?;
        w.write_all(&VERSION.to_le_bytes())?;
        w.write_all(&0u16.to_le_bytes())?; // flags 预留
        w.write_all(&count.to_le_bytes())?;
        w.write_all(&saved_at_ms.to_le_bytes())?;
        w.write_all(&header_crc.to_le_bytes())?;
        w.write_all(&crc.to_le_bytes())?;
        w.write_all(&payload)?;
        w.write_all(&config_hash.to_le_bytes())?;
        w.flush()?;
        // 落盘后才 rename：否则断电可能留下「rename 成功但内容在页缓存里丢了」的空文件。
        w.get_ref().sync_all()?;
        Ok(())
    })();
    if let Err(err) = write_res.and_then(|()| fs::rename(&tmp, path)) {
        let _ = fs::remove_file(&tmp);
        return Err(err);
    }
    // rename 后 fsync 父目录，降低断电丢失目录项的风险（部分文件系统不支持则忽略）。
    #[cfg(unix)]
    if let Some(parent) = path.parent() {
        if let Ok(dir) = fs::File::open(parent) {
            let _ = dir.sync_all();
        }
    }
    Ok(())
}

/// 清理崩溃遗留的快照临时文件（`filesearch-index.snap.*.tmp`）。
pub fn cleanup_stale_temps(snap_path: &Path) {
    let Some(parent) = snap_path.parent() else {
        return;
    };
    let Ok(entries) = fs::read_dir(parent) else {
        return;
    };
    let prefix = "filesearch-index.snap.";
    let mut removed = 0usize;
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if name_str.starts_with(prefix) && name_str.ends_with(".tmp") {
            if fs::remove_file(entry.path()).is_ok() {
                removed += 1;
            }
        }
    }
    if removed > 0 {
        crate::log_info!("cleaned up {} stale snapshot temp files", removed);
    }
}

/// 读快照并直接解码进 `IndexStore`（全程复用单块 `scratch`，零临时 `String` 分配）。
///
/// 任何异常（不存在 / magic 不对 / 版本不符 / flags 非零 / CRC 失败 / 长度异常）
/// 一律返回 `None`，由调用方当作「没有快照」静默重建。
/// 当配置指纹不匹配时，仅保留 `allow_on_mismatch(path)` 为 `true` 的条目。
pub fn load_filtered<F>(path: &Path, config_hash: u64, mut allow_on_mismatch: F) -> Option<Loaded>
where
    F: FnMut(&str) -> bool,
{
    let buf = fs::read(path).ok()?;
    if buf.len() < HEADER_SIZE + FOOTER_SIZE {
        return None;
    }
    if &buf[0..4] != MAGIC {
        return None;
    }
    let version = u16::from_le_bytes([buf[4], buf[5]]);
    if version != VERSION {
        return None;
    }
    let flags = u16::from_le_bytes([buf[6], buf[7]]);
    if flags != 0 {
        return None;
    }
    let count = u32::from_le_bytes([buf[8], buf[9], buf[10], buf[11]]) as usize;
    let saved_at_ms = i64::from_le_bytes(buf[12..20].try_into().ok()?);
    let expected_header_crc = u32::from_le_bytes(buf[20..24].try_into().ok()?);
    let expected_crc = u32::from_le_bytes(buf[24..28].try_into().ok()?);

    if crc32(&buf[0..20]) != expected_header_crc {
        return None;
    }

    let payload_end = buf.len() - FOOTER_SIZE;
    if payload_end < HEADER_SIZE {
        return None;
    }
    let payload = &buf[HEADER_SIZE..payload_end];
    if crc32(payload) != expected_crc {
        return None;
    }
    let stored_hash = u64::from_le_bytes(buf[payload_end..].try_into().ok()?);
    let config_matches = stored_hash == config_hash;

    if count > payload.len() / ENTRY_FIXED {
        return None;
    }

    let mut cur = 0usize;
    let read_u32 = |p: &[u8], c: &mut usize| -> Option<u32> {
        let slice = p.get(*c..*c + 4)?;
        *c += 4;
        Some(u32::from_le_bytes(slice.try_into().ok()?))
    };
    let read_u16 = |p: &[u8], c: &mut usize| -> Option<u16> {
        let slice = p.get(*c..*c + 2)?;
        *c += 2;
        Some(u16::from_le_bytes(slice.try_into().ok()?))
    };
    let read_i64 = |p: &[u8], c: &mut usize| -> Option<i64> {
        let slice = p.get(*c..*c + 8)?;
        *c += 8;
        Some(i64::from_le_bytes(slice.try_into().ok()?))
    };
    let read_u64 = |p: &[u8], c: &mut usize| -> Option<u64> {
        let slice = p.get(*c..*c + 8)?;
        *c += 8;
        Some(u64::from_le_bytes(slice.try_into().ok()?))
    };

    // 1. 解码目录表（直接压平入单段 dir_arena，零 Arc<str> 堆分配与零 HashMap 开销）
    let dir_count = read_u32(payload, &mut cur)? as usize;
    if dir_count > payload.len() / DIR_FIXED {
        return None;
    }
    let mut dir_arena: Vec<u8> = Vec::with_capacity(dir_count.saturating_mul(48));
    let mut dir_str_offsets: Vec<u32> = Vec::with_capacity(dir_count + 1);
    dir_str_offsets.push(0);
    let mut dir_metas: Vec<DirMeta> = Vec::with_capacity(dir_count);
    let mut dir_scratch = String::with_capacity(128);
    for _ in 0..dir_count {
        let dm = read_i64(payload, &mut cur)?;
        let dc = read_i64(payload, &mut cur)?;
        let prefix_len = read_u16(payload, &mut cur)? as usize;
        let suffix_len = read_u16(payload, &mut cur)? as usize;
        if prefix_len > dir_scratch.len() || !dir_scratch.is_char_boundary(prefix_len) {
            return None;
        }
        let suffix = std::str::from_utf8(payload.get(cur..cur + suffix_len)?).ok()?;
        cur += suffix_len;
        dir_scratch.truncate(prefix_len);
        dir_scratch.push_str(suffix);
        dir_arena.extend_from_slice(dir_scratch.as_bytes());
        dir_str_offsets.push(dir_arena.len() as u32);
        dir_metas.push(DirMeta::new(dm, dc));
    }

    // 2. 解码预构建 UniqueName 与三大 arena（校验 UTF-8 与全部偏移边界）
    let unique_count = read_u32(payload, &mut cur)? as usize;
    if unique_count > payload.len() / UNIQUE_FIXED {
        return None;
    }
    let mut unique_names: Vec<UniqueName> = Vec::with_capacity(unique_count);
    for _ in 0..unique_count {
        let lower_off = read_u32(payload, &mut cur)?;
        let char_mask = read_u32(payload, &mut cur)?;
        let pinyin_off = read_u32(payload, &mut cur)?;
        let name_len = read_u16(payload, &mut cur)?;
        unique_names.push(UniqueName {
            lower_off,
            char_mask,
            pinyin_off,
            name_len,
            _pad: 0,
        });
    }

    let lower_len = read_u32(payload, &mut cur)? as usize;
    let lower_slice = payload.get(cur..cur + lower_len)?;
    cur += lower_len;
    let orig_len = read_u32(payload, &mut cur)? as usize;
    let orig_slice = payload.get(cur..cur + orig_len)?;
    cur += orig_len;
    let pinyin_len = read_u32(payload, &mut cur)? as usize;
    let pinyin_slice = payload.get(cur..cur + pinyin_len)?;
    cur += pinyin_len;

    // 校验所有 UniqueName 偏移与 UTF-8 合法性，防止损坏快照触发 UB。
    for u in &unique_names {
        let ls = u.lower_off as usize;
        let le = ls.checked_add(u.name_len as usize)?;
        if std::str::from_utf8(lower_slice.get(ls..le)?).is_err() {
            return None;
        }
        if u.pinyin_off != u32::MAX {
            let ps = u.pinyin_off as usize;
            let pcount = *pinyin_slice.get(ps + 4)? as usize;
            let mut ppos = ps + 5;
            for _ in 0..pcount {
                let slen = u16::from_le_bytes(pinyin_slice.get(ppos..ppos + 2)?.try_into().ok()?)
                    as usize;
                ppos += 2;
                if std::str::from_utf8(pinyin_slice.get(ppos..ppos + slen)?).is_err() {
                    return None;
                }
                ppos += slen;
            }
        }
    }

    let saved_at_sec = saved_at_ms / 1000;

    // 3a. 快路径（config_matches == true）：直接零重建组装 IndexStore！
    if config_matches {
        let mut dir_offsets: Vec<u32> = Vec::with_capacity(dir_count + 1);
        let mut dir_docs: Vec<u32> = Vec::with_capacity(count);
        let mut entries: Vec<CompactEntry> = Vec::with_capacity(count);
        let mut metas: Vec<MetaCell> = Vec::with_capacity(count);
        dir_offsets.push(0);

        for d in 0..dir_count {
            let doc_count = read_u32(payload, &mut cur)? as usize;
            if doc_count > (payload.len() - cur) / ENTRY_FIXED {
                return None;
            }
            for _ in 0..doc_count {
                let name_id = read_u32(payload, &mut cur)?;
                let orig_off = read_u32(payload, &mut cur)?;
                let name_len = read_u16(payload, &mut cur)?;
                let kind = *payload.get(cur)?;
                let flags = *payload.get(cur + 1)?;
                cur += 2;
                let size = read_u64(payload, &mut cur)?;
                let mtime = read_i64(payload, &mut cur)?;

                let u = unique_names.get(name_id as usize)?;
                if u.name_len != name_len {
                    return None;
                }
                if orig_off != u32::MAX {
                    let os = orig_off as usize;
                    let oe = os.checked_add(name_len as usize)?;
                    if std::str::from_utf8(orig_slice.get(os..oe)?).is_err() {
                        return None;
                    }
                }
                let doc_id = entries.len() as u32;
                entries.push(CompactEntry {
                    parent_id: d as u32,
                    name_id,
                    orig_off,
                    name_len,
                    kind,
                    _pad: 0,
                });
                metas.push(MetaCell::new_restored(
                    size,
                    mtime,
                    (flags & FLAG_EVER_VERIFIED) != 0,
                ));
                dir_docs.push(doc_id);
            }
            dir_offsets.push(dir_docs.len() as u32);
        }

        let store = IndexStore::from_snapshot_v3(
            dir_arena,
            dir_str_offsets,
            dir_metas,
            dir_offsets,
            dir_docs,
            unique_names,
            lower_slice.to_vec(),
            orig_slice.to_vec(),
            pinyin_slice.to_vec(),
            entries,
            metas,
            saved_at_sec,
            true,
        );
        return Some(Loaded {
            store,
            config_matches: true,
        });
    }

    // 3b. 配置变更慢路径：按 allow_on_mismatch 过滤重建。
    let mut builder = IndexBuilder::with_capacity(count);
    for d in 0..dir_count {
        let doc_count = read_u32(payload, &mut cur)? as usize;
        if doc_count > (payload.len() - cur) / ENTRY_FIXED {
            return None;
        }
        let ds = dir_str_offsets[d] as usize;
        let de = dir_str_offsets[d + 1] as usize;
        let dir_str = std::str::from_utf8(&dir_arena[ds..de]).ok()?;
        let (dm, dc) = dir_metas[d].load();
        let mut mapped_dir: Option<u32> = None;
        for _ in 0..doc_count {
            let name_id = read_u32(payload, &mut cur)?;
            let orig_off = read_u32(payload, &mut cur)?;
            let name_len = read_u16(payload, &mut cur)?;
            let kind = *payload.get(cur)?;
            let flags = *payload.get(cur + 1)?;
            cur += 2;
            let size = read_u64(payload, &mut cur)?;
            let mtime = read_i64(payload, &mut cur)?;

            let u = unique_names.get(name_id as usize)?;
            if u.name_len != name_len {
                return None;
            }
            let name_bytes = if orig_off == u32::MAX {
                let ls = u.lower_off as usize;
                lower_slice.get(ls..ls + name_len as usize)?
            } else {
                let os = orig_off as usize;
                orig_slice.get(os..os + name_len as usize)?
            };
            let name = std::str::from_utf8(name_bytes).ok()?;
            let full = join_dir_name(dir_str, name);
            if !allow_on_mismatch(&full) {
                continue;
            }
            let pid = *mapped_dir.get_or_insert_with(|| {
                let id = builder.intern_dir(dir_str);
                builder.set_dir_meta(id, dm, dc);
                id
            });
            builder.push_in_dir_restored(
                pid,
                name,
                u32::from(kind),
                size,
                mtime,
                (flags & FLAG_EVER_VERIFIED) != 0,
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

#[cfg(test)]
pub fn load(path: &Path, config_hash: u64) -> Option<Loaded> {
    load_filtered(path, config_hash, |_| true)
}

/// 计算两个字符串的公共前缀字节数，结果保证落在 char 边界上。
fn shared_prefix(a: &str, b: &str) -> usize {
    let mut len = a
        .as_bytes()
        .iter()
        .zip(b.as_bytes())
        .take_while(|(x, y)| x == y)
        .count();
    // 逐字节比较可能停在多字节字符中间，回退到合法边界。
    while len > 0 && !b.is_char_boundary(len) {
        len -= 1;
    }
    len
}

/// 标准 IEEE CRC32。
///
/// 用 `crc32fast` 而不是自己查表：实测自写查表法只有约 153 MB/s
/// （6MB 快照要 39ms，占了加载时间的大头），而 `crc32fast` 在小文件上走
/// pclmulqdq/CRC32 硬件指令，同一份数据是 GB/s 量级。
/// 快照校验是冷启动的关键路径，这一项值得引入依赖。
fn crc32(data: &[u8]) -> u32 {
    crc32fast::hash(data)
}

/// 仅供基准测试访问 CRC32。
#[cfg(test)]
pub fn crc32_for_bench(data: &[u8]) -> u32 {
    crc32(data)
}

/// 配置指纹：roots + excludes 的确定性 FNV-1a 64 位哈希（跨 Rust 工具链版本稳定）。
pub fn config_hash(roots: &[String], exclude_names: &[String], exclude_paths: &[String]) -> u64 {
    const OFFSET_BASIS: u64 = 0xcbf2_9ce4_8422_2325;
    const PRIME: u64 = 0x0000_0100_0000_01b3;

    let mut hash = OFFSET_BASIS;
    let mut feed_bytes = |bytes: &[u8]| {
        for &b in bytes {
            hash ^= b as u64;
            hash = hash.wrapping_mul(PRIME);
        }
    };
    for group in [roots, exclude_names, exclude_paths] {
        feed_bytes(&(group.len() as u64).to_le_bytes());
        for item in group {
            feed_bytes(&(item.len() as u64).to_le_bytes());
            feed_bytes(item.as_bytes());
        }
        feed_bytes(&[0xFF]);
    }
    hash
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::file_kind::KIND_DOCUMENT;
    use crate::model::IndexBuilder;
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::sync::Arc;

    fn scratch(tag: &str) -> std::path::PathBuf {
        static SEQ: AtomicU64 = AtomicU64::new(0);
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("target/test-tmp")
            .join(format!(
                "snap_{tag}_{}_{}",
                std::process::id(),
                SEQ.fetch_add(1, Ordering::Relaxed)
            ));
        fs::create_dir_all(&dir).unwrap();
        dir.join(SNAPSHOT_FILE)
    }

    fn store_of(items: &[(&str, u64, i64)]) -> IndexStore {
        let mut b = IndexBuilder::with_capacity(items.len());
        for &(p, size, mtime) in items {
            b.push_path(p, KIND_DOCUMENT, size, mtime);
        }
        b.finish()
    }

    #[test]
    fn roundtrip_preserves_fields() {
        let file = scratch("roundtrip");
        let store = store_of(&[
            ("/a/b/one.txt", 11, 100),
            ("/a/b/two.txt", 22, 200),
            ("/a/c/中文.pdf", 33, 300),
        ]);
        save(&file, &store, 42, 12345).unwrap();

        let loaded = load(&file, 42).expect("应能读回");
        assert_eq!(loaded.store.len(), 3);
        assert!(loaded.config_matches);

        let paths: Vec<String> = (0..loaded.store.len())
            .map(|i| loaded.store.full_path(i))
            .collect();
        assert_eq!(paths, vec!["/a/b/one.txt", "/a/b/two.txt", "/a/c/中文.pdf"]);
        assert_eq!(loaded.store.metas[0].load(), (11, 100));
        assert_eq!(loaded.store.metas[2].load(), (33, 300));
        let _ = fs::remove_dir_all(file.parent().unwrap());
    }

    #[test]
    fn restored_entries_are_never_verified() {
        let file = scratch("verified");
        let store = store_of(&[("/a/x.txt", 99, 111)]);
        save(&file, &store, 1, 1).unwrap();

        let loaded = load(&file, 1).unwrap();
        let idx = crate::index::FileIndex::new();
        idx.restore(loaded.store);
        let restored = idx.current_store();
        for gen in 0..3u64 {
            assert!(!restored.metas[0].is_verified(gen));
        }
        assert_eq!(restored.metas[0].load(), (99, 111));
        let _ = fs::remove_dir_all(file.parent().unwrap());
    }

    #[test]
    fn crc_rejects_corrupted_payload() {
        let file = scratch("crc");
        save(&file, &store_of(&[("/a/x.txt", 1, 1)]), 0, 0).unwrap();
        let mut bytes = fs::read(&file).unwrap();
        let idx = HEADER_SIZE + 4;
        bytes[idx] ^= 0xFF;
        fs::write(&file, &bytes).unwrap();

        assert!(load(&file, 0).is_none());
        let _ = fs::remove_dir_all(file.parent().unwrap());
    }

    #[test]
    fn missing_file_returns_none() {
        assert!(load(Path::new("/definitely/not/here.snap"), 0).is_none());
    }

    #[test]
    fn truncated_file_returns_none() {
        let file = scratch("truncated");
        save(&file, &store_of(&[("/a/x.txt", 1, 1)]), 0, 0).unwrap();
        let bytes = fs::read(&file).unwrap();
        fs::write(&file, &bytes[..bytes.len() / 2]).unwrap();
        assert!(load(&file, 0).is_none());
        let _ = fs::remove_dir_all(file.parent().unwrap());
    }

    #[test]
    fn config_mismatch_still_loads() {
        let file = scratch("config");
        save(&file, &store_of(&[("/a/x.txt", 1, 1), ("/b/y.txt", 2, 2)]), 111, 0).unwrap();
        let loaded = load_filtered(&file, 999, |p| p.starts_with("/a/"))
            .expect("配置变了也要能按过滤条件加载");
        assert!(!loaded.config_matches);
        assert_eq!(loaded.store.len(), 1);
        assert_eq!(loaded.store.full_path(0), "/a/x.txt");
        let _ = fs::remove_dir_all(file.parent().unwrap());
    }

    #[test]
    fn shared_prefix_stops_at_char_boundary() {
        assert_eq!(shared_prefix("年度报告", "年度总结"), 6);
        assert_eq!(shared_prefix("abc", "abd"), 2);
        assert_eq!(shared_prefix("", "abc"), 0);
        assert_eq!(shared_prefix("abc", "abc"), 3);
        assert_eq!(shared_prefix("年度", "月份"), 0);
        assert_eq!(shared_prefix("年度", "年度报告"), 6);
    }

    #[test]
    fn prefix_compression_actually_shrinks() {
        let file = scratch("compress");
        let mut b = IndexBuilder::with_capacity(100);
        for i in 0..100 {
            b.push_path(
                &format!("/storage/Users/currentUser/Documents/工作/项目/file{i}.txt"),
                KIND_DOCUMENT,
                1,
                1,
            );
        }
        save(&file, &b.finish(), 0, 0).unwrap();
        let size = fs::metadata(&file).unwrap().len() as usize;
        let naive = 100 * (ENTRY_FIXED + 50);
        assert!(size < naive);
        let _ = fs::remove_dir_all(file.parent().unwrap());
    }

    #[test]
    fn empty_index_roundtrips() {
        let file = scratch("empty");
        save(&file, &IndexStore::empty(), 7, 7).unwrap();
        let loaded = load(&file, 7).expect("空快照也要能读");
        assert!(loaded.store.is_empty());
        let _ = fs::remove_dir_all(file.parent().unwrap());
    }

    #[test]
    fn overlong_path_is_dropped_not_truncated() {
        let file = scratch("overlong");
        let long_dir = format!("/{}", "a/".repeat(35_000));
        let long_path = format!("{long_dir}x.txt");
        assert!(long_path.len() > u16::MAX as usize);

        let mut b = IndexBuilder::with_capacity(2);
        b.push_path("/a/normal.txt", KIND_DOCUMENT, 1, 1);
        b.push_path(&long_path, KIND_DOCUMENT, 2, 2);
        save(&file, &b.finish(), 0, 0).unwrap();

        let loaded = load(&file, 0).expect("有超长条目时仍应能读回");
        assert_eq!(loaded.store.len(), 1);
        assert_eq!(loaded.store.full_path(0), "/a/normal.txt");
        assert_eq!(loaded.store.metas[0].load(), (1, 1));
        let _ = fs::remove_dir_all(file.parent().unwrap());
    }

    #[test]
    fn absurd_count_is_rejected_not_allocated() {
        let file = scratch("hugecount");
        save(&file, &store_of(&[("/a/x.txt", 1, 1)]), 0, 0).unwrap();
        let mut bytes = fs::read(&file).unwrap();
        bytes[8..12].copy_from_slice(&u32::MAX.to_le_bytes());
        fs::write(&file, &bytes).unwrap();
        assert!(load(&file, 0).is_none());
        let _ = fs::remove_dir_all(file.parent().unwrap());
    }

    #[test]
    fn prefix_len_on_char_boundary_is_rejected() {
        let file = scratch("badprefix");
        let store = store_of(&[("/a/x.txt", 1, 1), ("/a/年度报告.pdf", 2, 2)]);
        save(&file, &store, 0, 0).unwrap();
        let mut bytes = fs::read(&file).unwrap();
        bytes[HEADER_SIZE] ^= 0xFF;
        fs::write(&file, &bytes).unwrap();
        assert!(load(&file, 0).is_none());

        let ok = scratch("badprefix_ok");
        save(&ok, &store, 0, 0).unwrap();
        let loaded = load(&ok, 0).expect("合法快照应能读回");
        assert_eq!(loaded.store.len(), 2);
        assert!(loaded.store.find_by_path("/a/年度报告.pdf").is_some());

        let _ = fs::remove_dir_all(file.parent().unwrap());
        let _ = fs::remove_dir_all(ok.parent().unwrap());
    }

    #[test]
    fn header_corruption_is_rejected() {
        for offset in [0usize, 4, 6, 8, 12, 20, 24] {
            let file = scratch(&format!("hdr{offset}"));
            save(&file, &store_of(&[("/a/x.txt", 1, 1)]), 5, 5).unwrap();
            let mut bytes = fs::read(&file).unwrap();
            bytes[offset] ^= 0xFF;
            fs::write(&file, &bytes).unwrap();
            assert!(load(&file, 5).is_none());
            let _ = fs::remove_dir_all(file.parent().unwrap());
        }
    }

    #[test]
    fn concurrent_saves_produce_a_valid_file() {
        let file = scratch("concurrent");
        let a = Arc::new(store_of(&[("/a/1.txt", 1, 1)]));
        let b = Arc::new(store_of(&[("/b/2.txt", 2, 2)]));
        std::thread::scope(|s| {
            for _ in 0..4 {
                let f = file.clone();
                let a = Arc::clone(&a);
                s.spawn(move || {
                    let _ = save(&f, &a, 0, 0);
                });
                let f2 = file.clone();
                let b = Arc::clone(&b);
                s.spawn(move || {
                    let _ = save(&f2, &b, 0, 0);
                });
            }
        });
        let loaded = load(&file, 0).expect("并发写后仍应有完整快照");
        assert_eq!(loaded.store.len(), 1);
        let _ = fs::remove_dir_all(file.parent().unwrap());
    }

    #[test]
    fn v3_preserves_dir_meta_and_ever_verified_and_rejects_v2() {
        let file = scratch("v3_meta");
        let mut b = IndexBuilder::with_capacity(2);
        let d_id = b.intern_dir("/old_archive");
        b.set_dir_meta(d_id, 1_700_000_000, 1_700_000_050);
        b.push_in_dir_restored(d_id, "verified.pdf", KIND_DOCUMENT, 4096, 1_700_000_000, true);
        b.push_in_dir_restored(d_id, "unverified.txt", KIND_DOCUMENT, 0, 0, false);
        let store = b.finish();

        save(&file, &store, 99, 1_700_100_000_000).unwrap();
        let loaded = load(&file, 99).expect("V3 快照应成功加载");
        assert!(loaded.config_matches);
        assert_eq!(loaded.store.saved_at_sec, 1_700_100_000);
        assert!(loaded.store.config_matches_snapshot);

        let loaded_d = loaded.store.dir_id_of("/old_archive").unwrap();
        assert_eq!(loaded.store.dir_meta(loaded_d), (1_700_000_000, 1_700_000_050));

        let idx_v = loaded.store.find_in_dir(loaded_d, "verified.pdf").unwrap();
        let idx_u = loaded.store.find_in_dir(loaded_d, "unverified.txt").unwrap();
        assert!(loaded.store.metas[idx_v].is_ever_verified());
        assert!(!loaded.store.metas[idx_u].is_ever_verified());
        assert!(!loaded.store.dir_all_files_ever_verified(loaded_d));

        // 篡改版本号为 2，应静默拒绝（触发洁净冷启动重建）
        let mut bytes = fs::read(&file).unwrap();
        bytes[4..6].copy_from_slice(&2u16.to_le_bytes());
        fs::write(&file, &bytes).unwrap();
        assert!(load(&file, 99).is_none(), "旧版 V2 快照必须被拒绝");

        let _ = fs::remove_dir_all(file.parent().unwrap());
    }
}
