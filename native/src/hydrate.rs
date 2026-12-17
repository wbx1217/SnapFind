use crate::model::IndexStore;
use crate::scanner::read_meta_result;

/// 视口水合的单次硬上限。
pub const HYDRATE_LIMIT: usize = 64;

/// 单条水合结果。
pub struct Hydrated {
    pub path: String,
    pub size: u64,
    pub mtime: i64,
    pub verified: bool,
    pub failed: bool,
    pub not_found: bool,
}

/// 同步为指定 path 补齐元数据（上限 `HYDRATE_LIMIT` 条）。
/// 返回 `(水合结果, 本次是否向索引写入了新的 verified 元数据)`。
///
/// 通过 `IndexStore::find_by_path` O(1) 定位到 `doc_id`，
/// 锁外执行 `symlink_metadata` 并通过 `MetaCell::store` 无锁写回。
/// 已确认/已失败的条目直接返回当前原子值，避免重复 syscall。
pub fn hydrate_paths(store: &IndexStore, paths: &[String], gen: u64) -> (Vec<Hydrated>, bool) {
    let mut out = Vec::with_capacity(paths.len().min(HYDRATE_LIMIT));
    let mut mutated = false;
    for path in paths.iter().take(HYDRATE_LIMIT) {
        let Some(idx) = store.find_by_path(path.as_str()) else {
            continue;
        };
        if store.metas.is_live_attempted(idx, gen) {
            let verified = store.metas.is_live_verified(idx, gen);
            let failed = store.metas.is_failed(idx, gen);
            let (size, mtime) = store.metas.load(idx);
            out.push(Hydrated {
                path: path.clone(),
                size,
                mtime,
                verified,
                failed,
                not_found: false,
            });
            continue;
        }
        match read_meta_result(path.as_str()) {
            Ok((size, mtime)) => {
                store.metas.store(idx, size, mtime, gen);
                mutated = true;
                out.push(Hydrated {
                    path: path.clone(),
                    size,
                    mtime,
                    verified: true,
                    failed: false,
                    not_found: false,
                });
            }
            Err(err_kind) => {
                store.metas.mark_failed(idx, gen);
                let not_found = err_kind == std::io::ErrorKind::NotFound;
                let (size, mtime) = store.metas.load(idx);
                out.push(Hydrated {
                    path: path.clone(),
                    size,
                    mtime,
                    verified: false,
                    failed: true,
                    not_found,
                });
            }
        }
    }
    (out, mutated)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::file_kind::KIND_DOCUMENT;
    use crate::model::IndexBuilder;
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

    #[test]
    fn hydrate_fills_and_marks_verified() {
        let dir = scratch("ok");
        let f = dir.join("a.txt");
        std::fs::write(&f, b"12345").unwrap();
        let p = f.to_string_lossy().into_owned();

        let mut b = IndexBuilder::with_capacity(1);
        b.push_path(&p, KIND_DOCUMENT, 0, 0);
        let store = b.finish();

        let (out, mutated) = hydrate_paths(&store, &[p], 7);
        assert!(mutated);
        assert_eq!(out.len(), 1);
        assert!(out[0].verified);
        assert!(!out[0].failed);
        assert_eq!(out[0].size, 5);
        assert!(store.metas.is_verified(0, 7));
        assert!(!store.metas.is_verified(0, 8));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn hydrate_failure_keeps_previous_value() {
        let p = "/definitely/not/here/gone.txt".to_string();
        let mut b = IndexBuilder::with_capacity(1);
        b.push_path(&p, KIND_DOCUMENT, 1234, 999);
        let store = b.finish();

        let (out, mutated) = hydrate_paths(&store, &[p], 7);
        assert!(!mutated);
        assert_eq!(out.len(), 1);
        assert!(!out[0].verified);
        assert!(out[0].failed);
        assert_eq!(out[0].size, 1234);
        assert_eq!(store.metas.load(0), (1234, 999));
    }

    #[test]
    fn hydrate_respects_limit() {
        let dir = scratch("limit");
        let mut b = IndexBuilder::with_capacity(10);
        let mut paths = Vec::new();
        for i in 0..10 {
            let f = dir.join(format!("f{i}.txt"));
            std::fs::write(&f, b"x").unwrap();
            let p = f.to_string_lossy().into_owned();
            b.push_path(&p, KIND_DOCUMENT, 0, 0);
            paths.push(p);
        }
        let store = b.finish();
        let many: Vec<String> = (0..(HYDRATE_LIMIT + 20))
            .map(|i| paths[i % paths.len()].clone())
            .collect();
        let (out, _) = hydrate_paths(&store, &many, 1);
        assert_eq!(out.len(), HYDRATE_LIMIT);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn hydrate_live_refreshes_inherited_entry() {
        let dir = scratch("inherited");
        let f = dir.join("doc.txt");
        std::fs::write(&f, b"updated_12").unwrap();
        let p = f.to_string_lossy().into_owned();
        let dir_str = dir.to_string_lossy().into_owned();

        let mut b = IndexBuilder::with_capacity(1);
        let d_id = b.intern_dir(&dir_str);
        // 模拟增量剪枝继承自快照的旧元数据（size=3），本代 gen=5 下 is_verified=true 但 is_live_verified=false
        b.push_in_dir_inherited(d_id, "doc.txt", KIND_DOCUMENT, 3, 100, 5);
        let store = b.finish();
        assert!(store.metas.is_verified(0, 5));
        assert!(!store.metas.is_live_verified(0, 5));

        // 视口水合必须对 inherited 条目做真实 stat 并升级为 live_verified
        let (out, mutated) = hydrate_paths(&store, std::slice::from_ref(&p), 5);
        assert!(mutated);
        assert_eq!(out.len(), 1);
        assert!(out[0].verified);
        assert_eq!(out[0].size, 10);
        assert!(store.metas.is_live_verified(0, 5));

        // 升级为 live_verified 后，同代二次水合应跳过 stat（mutated=false）
        let (out2, mutated2) = hydrate_paths(&store, std::slice::from_ref(&p), 5);
        assert!(!mutated2);
        assert_eq!(out2[0].size, 10);

        let _ = std::fs::remove_dir_all(&dir);
    }
}
