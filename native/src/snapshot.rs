//! 索引快照：把「名字 + 上次已知的 size/mtime」落盘，下次启动直接读回来。
//!
//! 只解决一件事：**冷启动不必重新 readdir 全盘**（6.4s → 约 200ms）。
//! 它**不解决**「元数据是否最新」——读回来的 size/mtime 一律标记为未确认，
//! 由后续扫描与视口水合覆盖。这条边界必须清楚：快照是草稿，不是真相。
//!
//! 格式（小端）：
//! ```text
//! Header 28B
//!   magic       "FSSR"   4B
//!   version     u16      2B   不匹配直接丢弃
//!   flags       u16      2B   预留
//!   count       u32      4B
//!   saved_at_ms i64      8B
//!   header_crc  u32      4B   覆盖上面 20 字节，防止头部单 bit 翻转
//!   payload_crc u32      4B
//! Payload 变长，每条：
//!   kind        u32      4B
//!   size        u64      8B
//!   mtime       i64      8B
//!   prefix_len  u16      2B   与上一条 path 的公共前缀字节数
//!   suffix_len  u16      2B
//!   suffix      bytes    nB
//! Footer 8B
//!   config_hash u64      8B   hash(roots + excludes)，仅作诊断
//! ```
//!
//! 为什么存 path 不存 name：name 就是 path 最后一段，加载时 rsplit 还原即可，
//! 208k 次 rsplit 约 10ms，换来快照小约 30%。

use crate::model::{split_parent_name, IndexBuilder, IndexStore};
use std::fs;
use std::io::Write;
use std::path::Path;

const MAGIC: &[u8; 4] = b"FSSR";
/// 格式版本。任何字段布局变化都必须 +1，旧快照会被当作「没有快照」丢弃。
const VERSION: u16 = 2;
const HEADER_SIZE: usize = 28;
const FOOTER_SIZE: usize = 8;
/// 单条定长部分：kind(4) + size(8) + mtime(8) + prefix_len(2) + suffix_len(2)
const ENTRY_FIXED: usize = 24;

/// 快照文件名。放在应用沙箱的 cache 目录（ext4/f2fs），不能放 hmdfs。
pub const SNAPSHOT_FILE: &str = "filesearch-index.snap";

/// 加载结果：直接构建成紧凑 `IndexStore`，消除中间 `Vec<RawEntry>` 的几十万次 `String` 分配。
pub struct Loaded {
    pub store: IndexStore,
    /// 与当前配置算出的 hash 是否一致。不一致**不丢弃**——按调用方谓词过滤后恢复，
    /// 比「丢快照 + 全量重建」体验好得多。
    pub config_matches: bool,
}

/// 把索引写成快照。
///
/// 按路径字典序排序下标后再写，使相邻路径的前缀压缩最大化。排序与拼路径都在后台线程执行。
pub fn save(
    path: &Path,
    store: &IndexStore,
    config_hash: u64,
    saved_at_ms: i64,
) -> std::io::Result<()> {
    let mut order: Vec<usize> = (0..store.len()).collect();
    order.sort_unstable_by(|&a, &b| store.compare_path(a, b));

    // 预估容量：定长 24 + 平均后缀约 12 → 按 36 估，避免反复扩容。
    let mut payload: Vec<u8> = Vec::with_capacity(order.len() * 36);
    let mut prev_path = String::new();
    let mut written: u32 = 0;
    let mut dropped_overlong: usize = 0;

    for idx in order {
        let cur_path = store.full_path(idx);
        if cur_path.len() > u16::MAX as usize {
            dropped_overlong += 1;
            continue;
        }
        let (size, mtime) = store.metas[idx].load();
        let shared: usize = shared_prefix(&prev_path, &cur_path);
        let suffix: &[u8] = &cur_path.as_bytes()[shared..];
        debug_assert!(suffix.len() <= u16::MAX as usize);

        payload.extend_from_slice(&store.kind(idx).to_le_bytes());
        payload.extend_from_slice(&size.to_le_bytes());
        payload.extend_from_slice(&mtime.to_le_bytes());
        payload.extend_from_slice(&(shared as u16).to_le_bytes());
        payload.extend_from_slice(&(suffix.len() as u16).to_le_bytes());
        payload.extend_from_slice(suffix);
        prev_path = cur_path;
        written = written.saturating_add(1);
    }

    if dropped_overlong > 0 {
        crate::log_warn!(
            "snapshot save dropped {} entries with path > 65535 bytes",
            dropped_overlong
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
    // 头部里的时间戳仅作诊断，加载时不需要返回。
    let _saved_at_ms = i64::from_le_bytes(buf[12..20].try_into().ok()?);
    let expected_header_crc = u32::from_le_bytes(buf[20..24].try_into().ok()?);
    let expected_crc = u32::from_le_bytes(buf[24..28].try_into().ok()?);

    // 先校验头部 CRC：count 就在被覆盖的 20 字节里，
    // 头部任一 bit 翻转都能在分配内存之前被发现。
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

    // 双保险：即使 CRC 被同时伪造/碰撞，也绝不让 count 触发超大分配。
    // 每条至少占 ENTRY_FIXED 字节，所以这个上界恒成立。
    // 分配失败走 handle_alloc_error → abort（不是 unwind），NAPI 边界救不回来。
    if count > payload.len() / ENTRY_FIXED {
        return None;
    }

    // 直接解码进 IndexBuilder，全程只复用 scratch；同时利用快照有序特性缓存上一目录 ID，
    // 跳过 95%+ 的 dir_by_path 哈希查表。
    let mut builder = IndexBuilder::with_capacity(count);
    let mut scratch = String::with_capacity(256);
    let mut last_dir = String::with_capacity(128);
    let mut last_dir_id: u32 = u32::MAX;
    let mut cursor = 0usize;

    for _ in 0..count {
        if cursor + ENTRY_FIXED > payload.len() {
            return None;
        }
        let kind = u32::from_le_bytes(payload[cursor..cursor + 4].try_into().ok()?);
        let size = u64::from_le_bytes(payload[cursor + 4..cursor + 12].try_into().ok()?);
        let mtime = i64::from_le_bytes(payload[cursor + 12..cursor + 20].try_into().ok()?);
        let prefix_len =
            u16::from_le_bytes(payload[cursor + 20..cursor + 22].try_into().ok()?) as usize;
        let suffix_len =
            u16::from_le_bytes(payload[cursor + 22..cursor + 24].try_into().ok()?) as usize;
        cursor += ENTRY_FIXED;

        if cursor + suffix_len > payload.len()
            || prefix_len > scratch.len()
            || !scratch.is_char_boundary(prefix_len)
        {
            return None;
        }
        let suffix = std::str::from_utf8(&payload[cursor..cursor + suffix_len]).ok()?;
        cursor += suffix_len;

        scratch.truncate(prefix_len);
        scratch.push_str(suffix);

        if !config_matches && !allow_on_mismatch(scratch.as_str()) {
            continue;
        }
        let (dir, name) = split_parent_name(scratch.as_str());
        if name.is_empty() {
            continue;
        }
        let parent_id = if last_dir_id != u32::MAX && last_dir == dir {
            last_dir_id
        } else {
            let id = builder.intern_dir(dir);
            last_dir.clear();
            last_dir.push_str(dir);
            last_dir_id = id;
            id
        };
        builder.push_in_dir(parent_id, name, kind, size, mtime);
    }

    Some(Loaded {
        store: builder.finish(),
        config_matches,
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
}
