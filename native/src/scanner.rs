use crate::blacklist::is_excluded_name;
use crate::file_kind::{classify_lower, KIND_FOLDER};
use crate::index::{FileIndex, UpsertStat};
use crate::model::FileEntry;
use std::collections::HashSet;
use std::path::Path;
use std::sync::Arc;

const BATCH_SIZE: usize = 2048;

/// 一次扫描任务。代数由 `FileIndex::begin_generation` 分配，旧任务的写入与提交
/// 都会被索引层的代际门禁拒绝，因此这里只需要一个轻量的「提前退出」检查来省 I/O。
pub struct ScanJob {
    roots: Vec<String>,
    exclude_names: Vec<String>,
    exclude_paths: Vec<String>,
    index: Arc<FileIndex>,
    gen: u64,
}

/// 扫描过程中被静默降级的错误计数。索引仍照常产出，但收尾日志要留下诊断信号，
/// 否则用户只会看到「索引条数偏少」却无从排查。
#[derive(Default)]
struct ScanErrors {
    walk: usize,
    metadata: usize,
    no_name: usize,
}

impl ScanJob {
    pub fn new(
        roots: Vec<String>,
        exclude_names: Vec<String>,
        exclude_paths: Vec<String>,
        index: Arc<FileIndex>,
        gen: u64,
    ) -> Self {
        Self {
            roots,
            exclude_names,
            exclude_paths,
            index,
            gen,
        }
    }

    /// 线程创建失败返回 `Err`，绝不 panic：调用链经过 NAPI 的 extern "C" 边界。
    pub fn spawn(self) -> std::io::Result<()> {
        std::thread::Builder::new()
            .name("filesearch-scanner".to_string())
            .spawn(move || self.run())?;
        Ok(())
    }

    fn run(self) {
        let ScanJob {
            roots,
            exclude_names,
            exclude_paths,
            index,
            gen,
        } = self;

        // 排除规则在扫描开始时快照一次，由所有根共享：每个根只多一次 Arc 计数，
        // 不再重复克隆整份名单。闭包会被 jwalk 的多线程共享，所以只能用 Arc 而非借用。
        let exclude_names: Arc<[String]> = Arc::from(exclude_names);
        let exclude_paths: Arc<HashSet<String>> = Arc::new(exclude_paths.into_iter().collect());
        // 正确性不依赖这个检查（写锁内有代际门禁），它只用来尽早退出省 I/O，
        // 因此只在根目录与批次边界各查一次，不再每个条目都做一次原子读。
        let is_stale = || gen != index.generation();

        let mut batch: Vec<FileEntry> = Vec::with_capacity(BATCH_SIZE);
        let mut stat = UpsertStat::default();
        let mut errors = ScanErrors::default();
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
                let Ok(walk_entry) = walk_result else {
                    errors.walk += 1;
                    continue;
                };
                let file_type = walk_entry.file_type();
                let path = walk_entry.path();
                let Some(entry) = to_entry(&path, file_type.is_dir(), &mut errors) else {
                    continue;
                };
                batch.push(entry);
                if batch.len() >= BATCH_SIZE {
                    if is_stale() {
                        return;
                    }
                    stat.merge(index.upsert_batch(&mut batch, gen));
                }
            }
        }
        if is_stale() {
            return;
        }
        stat.merge(index.upsert_batch(&mut batch, gen));

        // 代际复核、删除、复位 scanning、发布 revision 由索引在同一把写锁内完成。
        // 返回 None 表示已被更新的扫描取代：本任务不提交任何东西，也不碰状态。
        let Some(removed) = index.commit_generation(gen) else {
            return;
        };
        println!(
            "[filesearch] scan gen={} +{} ~{} ={} -{} err(walk={} stat={} name={}) => {}",
            gen,
            stat.added,
            stat.updated,
            stat.unchanged,
            removed,
            errors.walk,
            errors.metadata,
            errors.no_name,
            index.len()
        );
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

/// 构造条目。`name_lower` 只小写一次，同时供搜索匹配与扩展名分类复用。
fn to_entry(path: &Path, is_dir: bool, errors: &mut ScanErrors) -> Option<FileEntry> {
    let name = match path.file_name() {
        Some(n) => n.to_string_lossy().into_owned(),
        None => {
            errors.no_name += 1;
            return None;
        }
    };
    // ASCII 小写化字节长度不变，保证匹配偏移能精确映射回原文件名。
    let name_lower = name.to_ascii_lowercase();
    let metadata = match std::fs::symlink_metadata(path) {
        Ok(m) => Some(m),
        Err(_) => {
            errors.metadata += 1;
            None
        }
    };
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
        classify_lower(&name_lower)
    };
    Some(FileEntry {
        name,
        // Arc<str> 与索引的 by_path 表共享同一份字符，避免 10 万条时多存一份路径。
        path: Arc::from(path.to_string_lossy().as_ref()),
        name_lower,
        kind,
        size,
        mtime,
    })
}
