use crate::blacklist::is_excluded_name;
use crate::file_kind::{classify, KIND_FOLDER};
use crate::index::FileIndex;
use crate::model::FileEntry;
use parking_lot::RwLock;
use std::collections::HashSet;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

const BATCH_SIZE: usize = 2048;

/// 一次扫描任务。generation 由调用方分配，旧任务检测到代数变化会自行退出。
pub struct ScanJob {
    roots: Vec<String>,
    exclude_names: Vec<String>,
    exclude_paths: Vec<String>,
    index: Arc<FileIndex>,
    generation: Arc<AtomicU64>,
    scanning: Arc<RwLock<bool>>,
    gen: u64,
}

impl ScanJob {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        roots: Vec<String>,
        exclude_names: Vec<String>,
        exclude_paths: Vec<String>,
        index: Arc<FileIndex>,
        generation: Arc<AtomicU64>,
        scanning: Arc<RwLock<bool>>,
        gen: u64,
    ) -> Self {
        Self {
            roots,
            exclude_names,
            exclude_paths,
            index,
            generation,
            scanning,
            gen,
        }
    }

    pub fn spawn(self) {
        std::thread::Builder::new()
            .name("filesearch-scanner".to_string())
            .spawn(move || self.run())
            .expect("failed to spawn scanner thread");
    }

    fn run(self) {
        let ScanJob {
            roots,
            exclude_names,
            exclude_paths,
            index,
            generation,
            scanning,
            gen,
        } = self;

        // 排除规则在扫描开始时快照一次，由所有根共享：每个根只多一次 Arc 计数，
        // 不再重复克隆整份名单。闭包会被 jwalk 的多线程共享，所以只能用 Arc 而非借用。
        let exclude_names: Arc<[String]> = Arc::from(exclude_names);
        let exclude_paths: Arc<HashSet<String>> = Arc::new(exclude_paths.into_iter().collect());
        let is_stale = || gen != generation.load(Ordering::SeqCst);

        let mut batch: Vec<FileEntry> = Vec::with_capacity(BATCH_SIZE);
        for root in &roots {
            if is_stale() {
                return;
            }
            let root_path = Path::new(root);
            if !root_path.is_dir() {
                continue;
            }
            let names = Arc::clone(&exclude_names);
            let paths = Arc::clone(&exclude_paths);
            for walk_result in jwalk::WalkDir::new(root_path)
                .follow_links(false) // 不跟随软链接，防止循环和越权访问
                .skip_hidden(true) // 跳过隐藏文件，与"智能过滤"目标一致
                .process_read_dir(move |_depth, _path, _state, children| {
                    // 在当前层就地剪掉被排除的目录，jwalk 不会再往下走：
                    // 1. 名字命中当前生效的排除名单（内置默认项 + 用户自定义项）；
                    // 2. 路径命中三态勾选产生的排除集合。
                    // 根目录自身不参与判断，因此用户显式勾选 node_modules 仍会被扫描。
                    children.retain(|child| keep_child(child, &names, &paths));
                })
                .into_iter()
            {
                if is_stale() {
                    return;
                }
                let Ok(walk_entry) = walk_result else {
                    continue;
                };
                let file_type = walk_entry.file_type();
                let path = walk_entry.path();
                let Some(entry) = to_entry(&path, file_type.is_dir()) else {
                    continue;
                };
                batch.push(entry);
                if batch.len() >= BATCH_SIZE {
                    index.append(&mut batch);
                }
            }
        }
        index.append(&mut batch);
        if !is_stale() {
            *scanning.write() = false;
        }
    }
}

/// 保留子条目：文件一律保留，目录要排除名单命中的名字。
///
/// 这里每个目录都要跑一次，是遍历过程里调用最频繁的判断，
/// 因此名字与路径都只以 `&str` 借用参与比较，只有真正入索引的条目才申请内存。
fn keep_child(
    child: &Result<jwalk::DirEntry<((), ())>, jwalk::Error>,
    exclude_names: &[String],
    exclude_paths: &HashSet<String>,
) -> bool {
    let Ok(entry) = child else {
        return true;
    };
    if !entry.file_type().is_dir() {
        return true;
    }
    let name = entry.file_name();
    if is_excluded_name(name.to_string_lossy().as_ref(), exclude_names) {
        return false;
    }
    !exclude_paths.contains(entry.path().to_string_lossy().as_ref())
}

fn to_entry(path: &Path, is_dir: bool) -> Option<FileEntry> {
    let name = path.file_name()?.to_string_lossy().into_owned();
    let metadata = std::fs::symlink_metadata(path).ok();
    let size = metadata.as_ref().map(|m| m.len()).unwrap_or(0);
    let mtime = metadata
        .as_ref()
        .and_then(|m| m.modified().ok())
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let kind = if is_dir {
        KIND_FOLDER
    } else {
        classify(&name)
    };
    // ASCII 小写化字节长度不变，保证匹配偏移能精确映射回原文件名。
    let name_lower = name.to_ascii_lowercase();
    Some(FileEntry {
        name,
        path: path.to_string_lossy().into_owned(),
        name_lower,
        kind,
        size,
        mtime,
    })
}
