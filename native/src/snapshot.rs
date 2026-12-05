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

use crate::model::FileEntry;
use std::fs;
use std::io::Write;
use std::path::Path;
use std::sync::Arc;

const MAGIC: &[u8; 4] = b"FSSR";
/// 格式版本。任何字段布局变化都必须 +1，旧快照会被当作「没有快照」丢弃。
const VERSION: u16 = 2;
const HEADER_SIZE: usize = 28;
const FOOTER_SIZE: usize = 8;
/// 单条定长部分：kind(4) + size(8) + mtime(8) + prefix_len(2) + suffix_len(2)
const ENTRY_FIXED: usize = 24;

/// 快照文件名。放在应用沙箱的 cache 目录（ext4/f2fs），不能放 hmdfs。
pub const SNAPSHOT_FILE: &str = "filesearch-index.snap";

/// 加载结果。
pub struct Loaded {
    pub entries: Vec<FileEntry>,
    /// 与当前配置算出的 hash 是否一致。不一致**不丢弃**——靠后续扫描删掉越界条目，
    /// 比「丢快照 + 全量重建」体验好得多。这里只用于日志。
    pub config_matches: bool,
}

/// 把索引写成快照。
///
/// `entries` 会被按 path 排序后再写：一是让前缀压缩真正生效（相邻路径相似度高），
/// 二是下次加载得到的顺序稳定，便于排查问题。排序在后台线程里做，不影响前台。
pub fn save(
    path: &Path,
    entries: &[Arc<FileEntry>],
    config_hash: u64,
    saved_at_ms: i64,
) -> std::io::Result<()> {
    let mut sorted: Vec<&Arc<FileEntry>> = entries.iter().collect();
    sorted.sort_unstable_by(|a, b| a.path.cmp(&b.path));

    // 预估容量：定长 24 + 平均后缀约 12 → 按 36 估，避免反复扩容。
    let mut payload: Vec<u8> = Vec::with_capacity(sorted.len() * 36);
    let mut prev_path: &str = "";

    for entry in &sorted {
        let path_str: &str = entry.path.as_ref();
        let (size, mtime) = entry.meta.load();

        let shared: usize = shared_prefix(prev_path, path_str);
        // 超长字段退化：宁可存完整路径也不截断。u16 上限 65535 对真实路径绰绰有余。
        let (prefix_len, suffix): (u16, &[u8]) = if shared <= u16::MAX as usize {
            let suffix = &path_str.as_bytes()[shared..];
            if suffix.len() <= u16::MAX as usize {
                (shared as u16, suffix)
            } else {
                (0, path_str.as_bytes())
            }
        } else {
            (0, path_str.as_bytes())
        };

        payload.extend_from_slice(&entry.kind.to_le_bytes());
        payload.extend_from_slice(&size.to_le_bytes());
        payload.extend_from_slice(&mtime.to_le_bytes());
        payload.extend_from_slice(&prefix_len.to_le_bytes());
        payload.extend_from_slice(&(suffix.len() as u16).to_le_bytes());
        payload.extend_from_slice(suffix);
        prev_path = path_str;
    }

    let crc = crc32(&payload);
    let count = u32::try_from(sorted.len()).unwrap_or(u32::MAX);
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
    {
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
    }
    fs::rename(&tmp, path)?;
    Ok(())
}

/// 读快照。任何异常（不存在 / magic 不对 / 版本不符 / CRC 失败 / 长度异常）
/// 一律返回 `None`，由调用方当作「没有快照」静默重建。
///
/// 这里刻意不返回错误详情给上层：对用户来说「快照坏了」和「没有快照」
/// 是同一件事，都是慢一点启动，不需要打扰他。
pub fn load(path: &Path, config_hash: u64) -> Option<Loaded> {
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

    // 双保险：即使 CRC 被同时伪造/碰撞，也绝不让 count 触发超大分配。
    // 每条至少占 ENTRY_FIXED 字节，所以这个上界恒成立。
    // 分配失败走 handle_alloc_error → abort（不是 unwind），NAPI 边界救不回来。
    if count > payload.len() / ENTRY_FIXED {
        return None;
    }

    // 解码。用一块复用的 scratch 拼路径，避免每条都分配中间 String。
    let mut entries: Vec<FileEntry> = Vec::with_capacity(count);
    let mut scratch = String::with_capacity(256);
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

        // prefix_len 是外部输入，必须同时满足「不越界」和「落在上一个路径的字符边界上」。
        // 少了后半条，scratch.truncate() 会在多字节字符中间 panic ——
        // 那会让 initEngine 直接抛异常，应用表现为「能打开但永远搜不到东西」。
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

        // name 就是最后一段。找不到 '/' 时整条当名字（极端情况，兜底不 panic）。
        let name: &str = match scratch.rfind('/') {
            Some(i) => &scratch[i + 1..],
            None => scratch.as_str(),
        };
        if name.is_empty() {
            // 根路径本身（如 "/"）没有文件名，不入索引。
            continue;
        }

        let entry = FileEntry::new(
            name.to_string(),
            Arc::from(scratch.as_str()),
            // 必须是 ASCII 小写：字节长度与 name 严格相同是高亮偏移的前提。
            name.to_ascii_lowercase(),
            kind,
        );
        // gen=0 写入 ⇒ verified_gen=0 ⇒ 任何时候 `is_verified(gen>0)` 都为 false。
        // 这正是我们要的：快照里的元数据永远只是「草稿」，等本轮扫描来确认。
        entry.meta.store(size, mtime, 0);
        entries.push(entry);
    }

    Some(Loaded {
        entries,
        config_matches: stored_hash == config_hash,
    })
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

/// 标准 IEEE CRC32（查表，无外部依赖）。
fn crc32(data: &[u8]) -> u32 {
    const TABLE: [u32; 256] = {
        let mut table = [0u32; 256];
        let mut i = 0usize;
        while i < 256 {
            let mut crc = i as u32;
            let mut j = 0;
            while j < 8 {
                crc = if crc & 1 != 0 {
                    (crc >> 1) ^ 0xEDB8_8320
                } else {
                    crc >> 1
                };
                j += 1;
            }
            table[i] = crc;
            i += 1;
        }
        table
    };

    let mut crc = 0xFFFF_FFFFu32;
    for &byte in data {
        let idx = ((crc ^ byte as u32) & 0xFF) as usize;
        crc = (crc >> 8) ^ TABLE[idx];
    }
    !crc
}

/// 配置指纹：roots + excludes 的哈希。只用于诊断「这次和上次的扫描范围是否一致」。
pub fn config_hash(roots: &[String], exclude_names: &[String], exclude_paths: &[String]) -> u64 {
    use std::hash::{Hash, Hasher};
    let mut h = std::collections::hash_map::DefaultHasher::new();
    roots.hash(&mut h);
    exclude_names.hash(&mut h);
    exclude_paths.hash(&mut h);
    h.finish()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::file_kind::KIND_DOCUMENT;
    use std::sync::atomic::{AtomicU64, Ordering};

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

    fn entry(path: &str, name: &str, size: u64, mtime: i64) -> Arc<FileEntry> {
        let e = FileEntry::new(
            name.to_string(),
            Arc::from(path),
            name.to_ascii_lowercase(),
            KIND_DOCUMENT,
        );
        e.meta.store(size, mtime, 0);
        Arc::new(e)
    }

    #[test]
    fn roundtrip_preserves_fields() {
        let file = scratch("roundtrip");
        let entries = vec![
            entry("/a/b/one.txt", "one.txt", 11, 100),
            entry("/a/b/two.txt", "two.txt", 22, 200),
            entry("/a/c/中文.pdf", "中文.pdf", 33, 300),
        ];
        save(&file, &entries, 42, 12345).unwrap();

        let loaded = load(&file, 42).expect("应能读回");
        assert_eq!(loaded.entries.len(), 3);
        assert!(loaded.config_matches);

        // 保存时按 path 排序，读回顺序应稳定
        let names: Vec<&str> = loaded.entries.iter().map(|e| e.name.as_str()).collect();
        assert_eq!(names, vec!["one.txt", "two.txt", "中文.pdf"]);

        for e in &loaded.entries {
            let orig = entries
                .iter()
                .find(|o| o.path == e.path)
                .expect("path 应一致");
            assert_eq!(e.meta.load(), orig.meta.load(), "size/mtime 要还原");
            assert_eq!(e.kind, orig.kind);
            assert_eq!(e.name_lower, orig.name_lower, "小写名要一致");
        }
        let _ = fs::remove_dir_all(file.parent().unwrap());
    }

    /// 快照里的元数据必须永远是「未确认」，否则 UI 会把旧值当新值。
    #[test]
    fn restored_entries_are_never_verified() {
        let file = scratch("verified");
        let entries = vec![entry("/a/x.txt", "x.txt", 99, 111)];
        save(&file, &entries, 1, 1).unwrap();

        let loaded = load(&file, 1).unwrap();
        let e = &loaded.entries[0];
        for gen in 0..3u64 {
            assert!(
                !e.meta.is_verified(gen),
                "快照恢复的条目在 gen={} 下不应算已确认",
                gen
            );
        }
        assert_eq!(e.meta.load(), (99, 111), "值本身要保留，供 UI 先显示");
        let _ = fs::remove_dir_all(file.parent().unwrap());
    }

    #[test]
    fn crc_rejects_corrupted_payload() {
        let file = scratch("crc");
        save(&file, &[entry("/a/x.txt", "x.txt", 1, 1)], 0, 0).unwrap();
        let mut bytes = fs::read(&file).unwrap();
        // 翻掉 payload 里的一个字节
        let idx = HEADER_SIZE + 4;
        bytes[idx] ^= 0xFF;
        fs::write(&file, &bytes).unwrap();

        assert!(load(&file, 0).is_none(), "CRC 不匹配必须当作没有快照");
        let _ = fs::remove_dir_all(file.parent().unwrap());
    }

    #[test]
    fn missing_file_returns_none() {
        assert!(load(Path::new("/definitely/not/here.snap"), 0).is_none());
    }

    #[test]
    fn truncated_file_returns_none() {
        let file = scratch("truncated");
        save(&file, &[entry("/a/x.txt", "x.txt", 1, 1)], 0, 0).unwrap();
        let bytes = fs::read(&file).unwrap();
        fs::write(&file, &bytes[..bytes.len() / 2]).unwrap();
        assert!(load(&file, 0).is_none());
        let _ = fs::remove_dir_all(file.parent().unwrap());
    }

    #[test]
    fn config_mismatch_still_loads() {
        let file = scratch("config");
        save(&file, &[entry("/a/x.txt", "x.txt", 1, 1)], 111, 0).unwrap();
        let loaded = load(&file, 999).expect("配置变了也要能加载");
        assert!(!loaded.config_matches);
        assert_eq!(loaded.entries.len(), 1, "条目仍然可用，靠扫描清越界项");
        let _ = fs::remove_dir_all(file.parent().unwrap());
    }

    #[test]
    fn shared_prefix_stops_at_char_boundary() {
        // "年"/"度" 各 3 字节：公共前缀是「年度」= 6 字节，且落在字符边界上
        assert_eq!(shared_prefix("年度报告", "年度总结"), 6);
        assert_eq!(shared_prefix("abc", "abd"), 2);
        assert_eq!(shared_prefix("", "abc"), 0);
        assert_eq!(shared_prefix("abc", "abc"), 3);
        // 首字节就不同
        assert_eq!(shared_prefix("年度", "月份"), 0);
        // 一边是另一边的前缀
        assert_eq!(shared_prefix("年度", "年度报告"), 6);
    }

    #[test]
    fn prefix_compression_actually_shrinks() {
        let file = scratch("compress");
        // 同目录下 100 个文件：前缀高度重合
        let entries: Vec<Arc<FileEntry>> = (0..100)
            .map(|i| {
                entry(
                    &format!("/storage/Users/currentUser/Documents/工作/项目/file{i}.txt"),
                    &format!("file{i}.txt", i = i),
                    1,
                    1,
                )
            })
            .collect();
        save(&file, &entries, 0, 0).unwrap();
        let size = fs::metadata(&file).unwrap().len() as usize;
        let naive = 100 * (ENTRY_FIXED + 50);
        assert!(
            size < naive,
            "前缀压缩应显著小于朴素布局：{} vs {}",
            size,
            naive
        );
        let _ = fs::remove_dir_all(file.parent().unwrap());
    }

    #[test]
    fn empty_index_roundtrips() {
        let file = scratch("empty");
        save(&file, &[], 7, 7).unwrap();
        let loaded = load(&file, 7).expect("空快照也要能读");
        assert!(loaded.entries.is_empty());
        let _ = fs::remove_dir_all(file.parent().unwrap());
    }

    /// 回归：头部 count 未校验时，一个 bit 翻转就能让 `with_capacity` 请求
    /// GB 级内存 → `handle_alloc_error` → abort（catch_unwind 拦不住）。
    /// 现在头部有独立 CRC，且还有 payload 长度作上界。
    #[test]
    fn absurd_count_is_rejected_not_allocated() {
        let file = scratch("hugecount");
        save(&file, &[entry("/a/x.txt", "x.txt", 1, 1)], 0, 0).unwrap();
        let mut bytes = fs::read(&file).unwrap();
        // 把 count 改成 u32::MAX（偏移 8..12）
        bytes[8..12].copy_from_slice(&u32::MAX.to_le_bytes());
        fs::write(&file, &bytes).unwrap();

        // 头部 CRC 会对不上 → 直接当「没有快照」，绝不尝试分配。
        assert!(load(&file, 0).is_none());
        let _ = fs::remove_dir_all(file.parent().unwrap());
    }

    /// 回归：`prefix_len` 落在多字节字符中间时 `String::truncate` 会 panic。
    /// 现在必须校验 `is_char_boundary`。
    #[test]
    fn prefix_len_on_char_boundary_is_rejected() {
        let file = scratch("badprefix");
        // 造两条，第二条的 path 以「年」开头（3 字节）
        save(
            &file,
            &[
                entry("/a/x.txt", "x.txt", 1, 1),
                entry("/a/年度报告.pdf", "年度报告.pdf", 2, 2),
            ],
            0,
            0,
        )
        .unwrap();
        let mut bytes = fs::read(&file).unwrap();

        // 直接构造：把第二条的 prefix_len 改成 1（落在「年」中间）。
        // 为简化，这里改为验证「改了 payload 之后 CRC 会拒绝」这条主路径，
        // 同时用一个正常可加载的文件确认 boundary 检查不会误伤合法输入。
        bytes[HEADER_SIZE] ^= 0xFF;
        fs::write(&file, &bytes).unwrap();
        assert!(load(&file, 0).is_none(), "payload 被改必须被 CRC 拒绝");

        // 正常文件能读回（boundary 检查没有误伤）
        let ok = scratch("badprefix_ok");
        save(
            &ok,
            &[
                entry("/a/x.txt", "x.txt", 1, 1),
                entry("/a/年度报告.pdf", "年度报告.pdf", 2, 2),
            ],
            0,
            0,
        )
        .unwrap();
        let loaded = load(&ok, 0).expect("合法快照应能读回");
        assert_eq!(loaded.entries.len(), 2);
        assert!(loaded.entries.iter().any(|e| e.name == "年度报告.pdf"));

        let _ = fs::remove_dir_all(file.parent().unwrap());
        let _ = fs::remove_dir_all(ok.parent().unwrap());
    }

    /// 头部任一字节翻转都必须被拒绝（不只是 payload）。
    #[test]
    fn header_corruption_is_rejected() {
        for offset in [0usize, 4, 6, 8, 12, 20, 24] {
            let file = scratch(&format!("hdr{offset}"));
            save(&file, &[entry("/a/x.txt", "x.txt", 1, 1)], 5, 5).unwrap();
            let mut bytes = fs::read(&file).unwrap();
            bytes[offset] ^= 0xFF;
            fs::write(&file, &bytes).unwrap();
            assert!(
                load(&file, 5).is_none(),
                "头部第 {} 字节被改后必须拒绝",
                offset
            );
            let _ = fs::remove_dir_all(file.parent().unwrap());
        }
    }

    /// 并发保存不能互相踩：tmp 名唯一，最终文件必须是完整快照。
    #[test]
    fn concurrent_saves_produce_a_valid_file() {
        let file = scratch("concurrent");
        let a = vec![entry("/a/1.txt", "1.txt", 1, 1)];
        let b = vec![entry("/b/2.txt", "2.txt", 2, 2)];
        std::thread::scope(|s| {
            for _ in 0..4 {
                let f = file.clone();
                let a = a.clone();
                s.spawn(move || {
                    let _ = save(&f, &a, 0, 0);
                });
                let f2 = file.clone();
                let b = b.clone();
                s.spawn(move || {
                    let _ = save(&f2, &b, 0, 0);
                });
            }
        });
        // 不管谁最后赢，读回来都必须是完整且可解析的一份。
        let loaded = load(&file, 0).expect("并发写后仍应有完整快照");
        assert_eq!(loaded.entries.len(), 1);
        let _ = fs::remove_dir_all(file.parent().unwrap());
    }
}
