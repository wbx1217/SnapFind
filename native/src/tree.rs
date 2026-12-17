use crate::blacklist::is_excluded_name;
use std::collections::BinaryHeap;
use std::fs;
use std::io;
use std::path::Path;

/// 目录树一个节点：名字 + 是否命中当前生效的排除名单（命中则界面置灰不可勾选）。
pub struct DirNode {
    pub name: String,
    pub blocked: bool,
}

/// 单层目录树返回上限，防止 FFI 传入异常大 limit 导致无界内存分配。
pub const MAX_TREE_LIMIT: usize = 4096;

/// 只列一层子目录（单次 `read_dir`），目录不可读/不存在时直接返回 `Err`，
/// 避免先探测可读性再二次打开目录的双重 I/O 与 TOCTOU 竞态。
///
/// 用**有界最大堆**保留排序键最小的 `limit` 项：`read_dir` 的顺序不稳定，
/// 「先按原序截断再排序」会漏掉字典序最靠前的目录；而全量收集又会在超大目录
/// 上占满内存。堆的内存上界是 `limit + 1`，同时保证结果真的是排序后的前 limit 条。
pub fn try_list_subdirs(
    path: &str,
    limit: usize,
    exclude_names: &[String],
) -> io::Result<Vec<DirNode>> {
    let entries = fs::read_dir(Path::new(path))?;
    let limit = limit.min(MAX_TREE_LIMIT);
    if limit == 0 {
        return Ok(Vec::new());
    }
    // (排序键, 名字, 是否置灰)：元组按字典序比较，堆顶即「键最大」的那一项。
    let initial_cap = limit.saturating_add(1);
    let mut heap: BinaryHeap<(String, String, bool)> = BinaryHeap::with_capacity(initial_cap);
    let mut read_errors: usize = 0;
    for entry in entries {
        let entry = match entry {
            Ok(e) => e,
            Err(_) => {
                read_errors += 1;
                continue;
            }
        };
        let Ok(file_type) = entry.file_type() else {
            read_errors += 1;
            continue;
        };
        if !file_type.is_dir() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().into_owned();
        // 与扫描侧 skip_hidden(true) 保持一致，隐藏目录不出现在树里。
        if name.starts_with('.') {
            continue;
        }
        let blocked = is_excluded_name(&name, exclude_names);
        // 与索引侧（IndexStore::name_lower）保持一致使用 ASCII 小写排序键。
        let key = name.to_ascii_lowercase();
        heap.push((key, name, blocked));
        if heap.len() > limit {
            heap.pop(); // 淘汰当前键最大的一项，留下的始终是最靠前的 limit 个
        }
    }
    if read_errors > 0 {
        // 不打印 path，避免用户目录名在 hilog 泄露。
        crate::log_warn!("list_subdirs: skipped {} unreadable entries", read_errors);
    }
    // into_sorted_vec 已是按排序键升序，无需再排一次。
    Ok(heap
        .into_sorted_vec()
        .into_iter()
        .map(|(_, name, blocked)| DirNode { name, blocked })
        .collect())
}

/// 兼容薄包装（仅测试用）：读目录失败时返回空数组。
#[cfg(test)]
pub fn list_subdirs(path: &str, limit: usize, exclude_names: &[String]) -> Vec<DirNode> {
    try_list_subdirs(path, limit, exclude_names).unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs::create_dir_all;
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::time::{SystemTime, UNIX_EPOCH};

    /// 每个用例独占一个目录，测试结束由 `Drop` 清理。
    ///
    /// 目录**不放在系统临时目录**：`cargo test` 起的测试进程在本机（以及 CI 沙箱）里
    /// 常常没有 `%TEMP%` 写权限，`create_dir` 直接 `PermissionDenied`(Os code 5)。
    /// 改用 cargo 自己的 target 目录——它是构建产物区，测试进程一定有写权限，
    /// 且 `cargo clean` 会连带清掉。
    ///
    /// 名字再叠 pid + 进程内自增序号 + 纳秒，保证并发用例（`cargo test` 默认多线程）
    /// 与并列运行的多份 cargo（不同 workspace）都不会撞名。
    struct TempRoot(std::path::PathBuf);

    impl std::ops::Deref for TempRoot {
        type Target = std::path::PathBuf;
        fn deref(&self) -> &Self::Target {
            &self.0
        }
    }

    impl Drop for TempRoot {
        fn drop(&mut self) {
            // 清理失败不影响断言结论：目录名唯一，残留不会污染下一次运行。
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    /// 测试专用根目录：`target/test-tmp`，随 cargo 构建产物一起清理。
    fn test_scratch_dir() -> std::path::PathBuf {
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("target/test-tmp")
    }

    fn temp_root(tag: &str) -> TempRoot {
        static SEQ: AtomicU64 = AtomicU64::new(0);
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let root = test_scratch_dir().join(format!(
            "tree_{tag}_{}_{}_{nanos}",
            std::process::id(),
            SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        assert!(!root.exists(), "temp dir name collided: {}", root.display());
        create_dir_all(root.join("Album")).unwrap();
        create_dir_all(root.join("build")).unwrap();
        create_dir_all(root.join(".hidden")).unwrap();
        create_dir_all(root.join("notes")).unwrap();
        fs::write(root.join("readme.txt"), b"x").unwrap();
        TempRoot(root)
    }

    #[test]
    fn lists_only_visible_dirs_sorted() {
        let root = temp_root("visible");
        let nodes = list_subdirs(root.to_str().unwrap(), 50, &[]);
        let names: Vec<&str> = nodes.iter().map(|n| n.name.as_str()).collect();
        assert_eq!(names, vec!["Album", "build", "notes"]);
    }

    #[test]
    fn marks_excluded_dirs_blocked() {
        let root = temp_root("blocked");
        let nodes = list_subdirs(root.to_str().unwrap(), 50, &["build".to_string()]);
        let build = nodes.iter().find(|n| n.name == "build").unwrap();
        assert!(build.blocked);
        let album = nodes.iter().find(|n| n.name == "Album").unwrap();
        assert!(!album.blocked);
    }

    #[test]
    fn empty_exclude_list_blocks_nothing() {
        let root = temp_root("no_exclude");
        let nodes = list_subdirs(root.to_str().unwrap(), 50, &[]);
        assert!(nodes.iter().all(|n| !n.blocked));
    }

    #[test]
    fn respects_limit_after_sort() {
        let root = temp_root("limit");
        let nodes = list_subdirs(root.to_str().unwrap(), 2, &[]);
        assert_eq!(nodes.len(), 2);
        assert_eq!(nodes[0].name, "Album");
        assert_eq!(nodes[1].name, "build");
    }

    /// A4 回归：字典序最靠前的目录若在 read_dir 里排得很靠后，也必须被选中。
    /// 旧实现「先按原序收 4*limit 再排序」在这里会漏掉 aaa。
    #[test]
    fn early_alphabetical_dir_is_not_lost_when_created_late() {
        let root = temp_root("late_aaa");
        for name in [
            "m", "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z",
        ] {
            create_dir_all(root.join(name)).unwrap();
        }
        // 最后创建，但字典序最小。
        create_dir_all(root.join("aaa")).unwrap();
        let nodes = list_subdirs(root.to_str().unwrap(), 3, &[]);
        let names: Vec<&str> = nodes.iter().map(|n| n.name.as_str()).collect();
        assert_eq!(names, vec!["aaa", "Album", "build"]);
    }

    #[test]
    fn zero_limit_returns_empty() {
        let root = temp_root("zero_limit");
        assert!(list_subdirs(root.to_str().unwrap(), 0, &[]).is_empty());
    }

    #[test]
    fn missing_path_returns_empty() {
        let nodes = list_subdirs("/definitely/not/here", 10, &[]);
        assert!(nodes.is_empty());
    }

    #[test]
    fn try_list_subdirs_returns_err_on_missing_path() {
        let err = try_list_subdirs("/definitely/not/here", 10, &[]);
        assert!(err.is_err());
    }
}
