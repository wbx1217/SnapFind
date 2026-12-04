use crate::blacklist::is_excluded_name;
use std::fs;
use std::path::Path;

/// 目录树一个节点：名字 + 是否命中当前生效的排除名单（命中则界面置灰不可勾选）。
pub struct DirNode {
    pub name: String,
    pub blocked: bool,
}

/// 只列一层子目录，供懒加载目录树使用。
/// 一次 read_dir 即可拿到类型，不需要对每个条目额外 stat。
/// `limit` 是展示上限，取"排序后的前 limit 条"，保证多次展开顺序稳定。
pub fn list_subdirs(path: &str, limit: usize, exclude_names: &[String]) -> Vec<DirNode> {
    let mut nodes: Vec<DirNode> = Vec::new();
    // 先按 limit 的若干倍收集，再排序截断；避免超大目录一次性占满内存。
    let collect_cap = limit.saturating_mul(4).max(limit);
    let dir_path = Path::new(path);
    let Ok(entries) = fs::read_dir(dir_path) else {
        return nodes;
    };
    for entry in entries.flatten() {
        if nodes.len() >= collect_cap {
            break;
        }
        let Ok(file_type) = entry.file_type() else {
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
        nodes.push(DirNode { name, blocked });
    }
    nodes.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    nodes.truncate(limit);
    nodes
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs::create_dir_all;

    fn temp_root(tag: &str) -> std::path::PathBuf {
        let root = std::env::temp_dir().join(format!("filesearch_tree_{tag}"));
        let _ = fs::remove_dir_all(&root);
        create_dir_all(root.join("Album")).unwrap();
        create_dir_all(root.join("build")).unwrap();
        create_dir_all(root.join(".hidden")).unwrap();
        create_dir_all(root.join("notes")).unwrap();
        fs::write(root.join("readme.txt"), b"x").unwrap();
        root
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
    }

    #[test]
    fn missing_path_returns_empty() {
        let nodes = list_subdirs("/definitely/not/here", 10, &[]);
        assert!(nodes.is_empty());
    }
}
