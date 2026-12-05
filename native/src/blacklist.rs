/// 目录名匹配：忽略大小写、精确匹配（不做通配符，也不匹配路径片段）。
///
/// 名单由 ArkTS 策略层（`ExcludePolicy`）组装后传入，Rust 只负责机制：
/// 内置默认项与用户自定义项的启用状态都在界面侧维护，若在 Rust 再存一份
/// 硬编码常量，就会出现"界面上关了、扫描还在排除"的两份真相。
pub fn is_excluded_name(name: &str, exclude_names: &[String]) -> bool {
    exclude_names
        .iter()
        .any(|item| item.eq_ignore_ascii_case(name))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn names(items: &[&str]) -> Vec<String> {
        items.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn matches_case_insensitively() {
        assert!(is_excluded_name("node_modules", &names(&["node_modules"])));
        assert!(is_excluded_name("Build", &names(&["build"])));
        assert!(is_excluded_name("DIST", &names(&["dist"])));
    }

    #[test]
    fn matches_non_ascii_names() {
        assert!(is_excluded_name("我的缓存", &names(&["我的缓存"])));
        assert!(!is_excluded_name("我的文档", &names(&["我的缓存"])));
    }

    #[test]
    fn empty_list_excludes_nothing() {
        assert!(!is_excluded_name("node_modules", &[]));
    }

    #[test]
    fn ignores_partial_and_path_like_input() {
        assert!(!is_excluded_name(
            "node_modules_backup",
            &names(&["node_modules"])
        ));
        assert!(!is_excluded_name("mybuild", &names(&["build"])));
        assert!(!is_excluded_name("/a/b/build", &names(&["build"])));
    }
}
