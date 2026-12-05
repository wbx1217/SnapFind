use crate::model::FileEntry;
use crate::scanner::read_meta;
use std::sync::Arc;

/// 视口水合的单次硬上限。
///
/// 依据：最大化窗口下实测可见 15.5 行，框架再预加载约 1 屏，
/// 按 4K 屏 / DPI 缩放取 16 行，乘 2 倍预加载、再乘 2 倍冗余 = 64。
/// 64 × 136 µs ≈ 8.7 ms，在 16.7 ms 帧预算内。
pub const HYDRATE_LIMIT: usize = 64;

/// 水合结果，逐条对应传入的条目（失败的条目 `verified = false`）。
pub struct Hydrated {
    pub entry: Arc<FileEntry>,
    pub size: u64,
    pub mtime: i64,
    pub verified: bool,
}

/// 同步为一批条目补齐元数据。
///
/// 调用方（NAPI 层）已经释放了索引读锁，这里只做纯粹的 `symlink_metadata`，
/// 结果通过 `MetaCell::store` 无锁写回 —— 因此这个函数既不持锁、
/// 也不会让扫描线程或搜索线程等待。
///
/// `gen` 用于标记「这是哪个扫描代确认的」；换代后自动失效。
pub fn hydrate(entries: &[Arc<FileEntry>], gen: u64) -> Vec<Hydrated> {
    let mut out = Vec::with_capacity(entries.len());
    for entry in entries.iter().take(HYDRATE_LIMIT) {
        match read_meta(entry.path.as_ref()) {
            Some((size, mtime)) => {
                entry.meta.store(size, mtime, gen);
                out.push(Hydrated {
                    entry: Arc::clone(entry),
                    size,
                    mtime,
                    verified: true,
                });
            }
            None => {
                // stat 失败（文件刚被删、权限不足）：保留原值，标记未确认，
                // 由 UI 决定显示旧值还是占位符。绝不写 0 覆盖掉可能有效的旧值。
                //
                // 但必须推进代际：否则这条会永远留在「未确认」集合里，
                // UI 每次滚动都把它重新送上来重试（与 scanner::stat_batch 对齐）。
                entry.meta.mark_failed(gen);
                let (size, mtime) = entry.meta.load();
                out.push(Hydrated {
                    entry: Arc::clone(entry),
                    size,
                    mtime,
                    verified: false,
                });
            }
        }
    }
    out
}

/// 只挑出「本代尚未确认」的条目，避免对已确认的行重复 stat。
pub fn take_unverified(entries: &[Arc<FileEntry>], gen: u64, limit: usize) -> Vec<Arc<FileEntry>> {
    entries
        .iter()
        .filter(|e| !e.meta.is_verified(gen))
        .take(limit)
        .map(Arc::clone)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::file_kind::KIND_DOCUMENT;
    use std::sync::atomic::{AtomicU64, Ordering};

    fn scratch(tag: &str) -> std::path::PathBuf {
        static SEQ: AtomicU64 = AtomicU64::new(0);
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("target/test-tmp")
            .join(format!(
                "hydrate_{tag}_{}_{}",
                std::process::id(),
                SEQ.fetch_add(1, Ordering::Relaxed)
            ));
        std::fs::create_dir_all(&root).unwrap();
        root
    }

    fn entry_for(path: &std::path::Path) -> Arc<FileEntry> {
        let name = path.file_name().unwrap().to_string_lossy().into_owned();
        Arc::new(FileEntry::new(
            name.clone(),
            Arc::from(path.to_string_lossy().as_ref()),
            name.to_ascii_lowercase(),
            KIND_DOCUMENT,
        ))
    }

    #[test]
    fn hydrate_fills_and_marks_verified() {
        let dir = scratch("ok");
        let f = dir.join("a.txt");
        std::fs::write(&f, b"12345").unwrap();
        let e = entry_for(&f);

        assert_eq!(e.meta.load(), (0, 0));
        let out = hydrate(&[Arc::clone(&e)], 7);
        assert_eq!(out.len(), 1);
        assert!(out[0].verified);
        assert_eq!(out[0].size, 5);
        assert_eq!(e.meta.load().0, 5);
        assert!(e.meta.is_verified(7));
        assert!(!e.meta.is_verified(8), "换代后失效");

        let _ = std::fs::remove_dir_all(&dir);
    }

    /// stat 失败必须保留旧值，不能拿 0 覆盖 —— 否则扫描中途删掉的文件
    /// 会让列表里的「1.2 MB」突然变成「0 B」。
    #[test]
    fn hydrate_failure_keeps_previous_value() {
        let e = Arc::new(FileEntry::with_meta(
            "gone.txt".to_string(),
            Arc::from("/definitely/not/here/gone.txt"),
            "gone.txt".to_string(),
            KIND_DOCUMENT,
            1234,
            999,
        ));
        let out = hydrate(&[Arc::clone(&e)], 7);
        assert_eq!(out.len(), 1);
        assert!(!out[0].verified);
        assert_eq!(out[0].size, 1234, "失败时返回旧值");
        assert_eq!(e.meta.load(), (1234, 999), "旧值不被清零");
    }

    #[test]
    fn take_unverified_skips_confirmed_entries() {
        let dir = scratch("unverified");
        let a = dir.join("a.txt");
        let b = dir.join("b.txt");
        std::fs::write(&a, b"1").unwrap();
        std::fs::write(&b, b"2").unwrap();
        let ea = entry_for(&a);
        let eb = entry_for(&b);

        // 确认 a，不确认 b
        ea.meta.store(1, 1, 5);
        let picked = take_unverified(&[Arc::clone(&ea), Arc::clone(&eb)], 5, 10);
        assert_eq!(picked.len(), 1);
        assert_eq!(picked[0].path.as_ref(), eb.path.as_ref());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn hydrate_respects_limit() {
        let dir = scratch("limit");
        let mut entries = Vec::new();
        for i in 0..10 {
            let f = dir.join(format!("f{i}.txt"));
            std::fs::write(&f, b"x").unwrap();
            entries.push(entry_for(&f));
        }
        let many: Vec<Arc<FileEntry>> = (0..(HYDRATE_LIMIT + 20))
            .map(|i| Arc::clone(&entries[i % entries.len()]))
            .collect();
        let out = hydrate(&many, 1);
        assert_eq!(out.len(), HYDRATE_LIMIT, "不得超过上限");

        let _ = std::fs::remove_dir_all(&dir);
    }
}
