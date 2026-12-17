//! Clean-room fuzzy/path ranking helpers for SnapFind similar-results fallback.

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum MatchClass {
    Fuzzy = 0,
    Contains = 1,
}

pub const HOME_BONUS: i32 = 8;
const FREE_DEPTH: usize = 5;
pub const MAX_DEPTH_PENALTY: i32 = 8;

#[inline]
pub fn path_bonus(dir_path: &str) -> i32 {
    let mut bonus = 0i32;
    if is_primary_user_dir(dir_path) {
        bonus += HOME_BONUS;
    }
    let depth = dir_path
        .bytes()
        .filter(|&b| b == b'/' || b == b'\\')
        .count();
    let extra = i32::try_from(depth.saturating_sub(FREE_DEPTH)).unwrap_or(i32::MAX);
    bonus -= extra.min(MAX_DEPTH_PENALTY);
    bonus
}

#[inline]
fn is_primary_user_dir(dir_path: &str) -> bool {
    for seg in dir_path.split(['/', '\\']) {
        if seg.eq_ignore_ascii_case("desktop")
            || seg.eq_ignore_ascii_case("documents")
            || seg.eq_ignore_ascii_case("download")
            || seg.eq_ignore_ascii_case("downloads")
        {
            return true;
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn path_bonus_prefers_user_dirs_and_penalizes_deep_paths() {
        assert!(path_bonus("/storage/Users/currentUser/Desktop") > 0);
        assert!(path_bonus("/a/b/c/d/e/f/g/h/i/j") < 0);
    }
}
