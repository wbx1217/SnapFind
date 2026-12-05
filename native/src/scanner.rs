use crate::blacklist::is_excluded_name;
use crate::file_kind::{classify_lower, KIND_FOLDER};
use crate::index::{FileIndex, UpsertStat};
use crate::model::FileEntry;
use std::collections::HashSet;
use std::path::Path;
use std::sync::Arc;

const BATCH_SIZE: usize = 2048;
/// 元数据扫描每批处理的条目数。太小会让写锁获取次数上升，太大会拉长单次停顿。
const META_BATCH: usize = 512;

/// 元数据扫描的并发度。
///
/// 实测（208k 条目、hmdfs）：串行 136µs/次，2 线程约 88µs/次（1.5×），
/// 4 线程反而更慢（FUSE 守护进程争锁 + 模拟器只有 4 核还要和系统服务抢）。
/// 所以固定 2 —— 这不是拍脑袋的保守值，是量出来的拐点。
const META_PARALLELISM: usize = 2;

/// 一次扫描任务。代数由 `FileIndex::begin_generation` 分配，旧任务的写入与提交
/// 都会被索引层的代际门禁拒绝，因此这里只需要一个轻量的「提前退出」检查来省 I/O。
pub struct ScanJob {
    roots: Vec<String>,
    exclude_names: Vec<String>,
    exclude_paths: Vec<String>,
    index: Arc<FileIndex>,
    gen: u64,
    /// 扫描成功收尾后的通知。用于触发快照落盘；
    /// 用回调而不是直接持有 engine 引用，避免 scanner ↔ engine 模块环。
    on_done: Option<Box<dyn Fn() + Send + Sync>>,
}

/// 命名空间阶段被静默降级的错误计数。索引仍照常产出，但收尾日志要留下诊断信号，
/// 否则用户只会看到「索引条数偏少」却无从排查。
///
/// 这里不统计 stat 失败：该阶段根本不 stat，元数据阶段的失败单独记在 `MetaStat`。
#[derive(Default)]
struct ScanErrors {
    walk: usize,
    no_name: usize,
}

/// 命名空间阶段的结果，供日志与后续阶段使用。
pub struct NamespaceStat {
    pub upsert: UpsertStat,
    pub removed: usize,
    pub errors_walk: usize,
    pub errors_no_name: usize,
    pub elapsed_ms: u128,
    pub total: usize,
}

/// 元数据阶段的结果。
pub struct MetaStat {
    pub verified: usize,
    pub failed: usize,
    pub elapsed_ms: u128,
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
            on_done: None,
        }
    }

    /// 设置扫描成功收尾后的回调（用于触发快照落盘）。
    pub fn with_done_callback(mut self, cb: Box<dyn Fn() + Send + Sync>) -> Self {
        self.on_done = Some(cb);
        self
    }

    /// 线程创建失败返回 `Err`，绝不 panic：调用链经过 NAPI 的 extern "C" 边界。
    pub fn spawn(self) -> std::io::Result<()> {
        std::thread::Builder::new()
            .name("filesearch-scanner".to_string())
            .spawn(move || self.run())?;
        Ok(())
    }

    fn run(self) {
        // 兜底：无论正常返回、提前 return 还是 panic 展开，都保证 scanning 被复位。
        // 线程是 detached 的，没有 join，一旦中途 panic 而没人复位，
        // UI 会永远停在「正在校准 45%」且 progress 不再变化。
        let mut guard = ScanGuard::new(&self.index, self.gen);

        // 把 on_done 提前取出：后面 self 会被部分移动（借用 self.gen 等）。
        let on_done = self.on_done.as_ref();
        // 阶段 1：只 readdir，建出全部名字。1.5 秒级，体积决定「能不能搜到」。
        let Some(ns) = self.scan_namespace() else {
            return; // 已被换代或无可遍历根，直接退出，不碰任何状态
        };
        crate::log_info!(
            "namespace gen={} +{} ~{} ={} -{} err(walk={} name={}) => {} in {}ms",
            self.gen,
            ns.upsert.added,
            ns.upsert.updated,
            ns.upsert.unchanged,
            ns.removed,
            ns.errors_walk,
            ns.errors_no_name,
            ns.total,
            ns.elapsed_ms
        );

        // 阶段 2：逐条 stat 补 size/mtime。18~38 秒级，决定「大小时间显示与排序」。
        let Some(meta) = self.scan_meta() else {
            return;
        };
        crate::log_info!(
            "meta gen={} verified={} failed={} in {}ms",
            self.gen,
            meta.verified,
            meta.failed,
            meta.elapsed_ms
        );

        // 收尾：复位 scanning、发布 revision。代际复核在同一把写锁内完成。
        if self.index.commit_generation(self.gen).is_some() {
            // commit 已经复位过 scanning，守卫不必再动。
            guard.finished = true;
            crate::log_info!("scan gen={} done => {} entries", self.gen, self.index.len());
            // 扫描完全结束才落盘：此时名字与元数据都是本轮真值，
            // 下次启动读到的草稿最准确。中途落盘会存下半成品。
            //
            // 用回调而不是直接调 engine：scanner 与 engine 是互相引用的关系，
            // 让 scanner 依赖 engine 会形成模块环。
            if let Some(cb) = on_done {
                cb();
            }
        }
    }
}

/// 扫描线程的兜底复位：`scanning` 绝不能永久留在 true。
///
/// 正常收尾走 `commit_generation`（它会复位），此时把 `finished` 置位；
/// 其他任何路径（提前 return、panic 展开）都靠 Drop 调 `abort_generation`。
/// `abort_generation` 本身有代际检查，旧代不会误清新代的状态。
struct ScanGuard {
    index: Arc<FileIndex>,
    gen: u64,
    finished: bool,
}

impl Drop for ScanGuard {
    fn drop(&mut self) {
        if !self.finished {
            self.index.abort_generation(self.gen);
        }
    }
}

/// 允许扫描的 `spawn` 在构造前移动 index。
impl ScanGuard {
    fn new(index: &Arc<FileIndex>, gen: u64) -> Self {
        Self {
            index: Arc::clone(index),
            gen,
            finished: false,
        }
    }
}

/// 当前代是否已被更新的扫描取代。正确性不依赖它（写锁内有门禁），
/// 只用来尽早退出省 I/O，所以只在根目录与批次边界查。
impl ScanJob {
    fn is_stale(&self) -> bool {
        self.gen != self.index.generation()
    }

    /// 阶段 1：只遍历目录树拿名字与类型，**不做任何 stat**。
    fn scan_namespace(&self) -> Option<NamespaceStat> {
        let started = std::time::Instant::now();
        // 排除规则在扫描开始时快照一次，由所有根共享：每个根只多一次 Arc 计数，
        // 不再重复克隆整份名单。闭包会被 jwalk 的多线程共享，所以只能用 Arc 而非借用。
        let exclude_names: Arc<[String]> = Arc::from(self.exclude_names.clone());
        let exclude_paths: Arc<HashSet<String>> =
            Arc::new(self.exclude_paths.iter().cloned().collect());

        let mut batch: Vec<FileEntry> = Vec::with_capacity(BATCH_SIZE);
        let mut stat = UpsertStat::default();
        let mut errors = ScanErrors::default();
        // 遍历本身 vs 建条目 vs 写索引分开计，才能定位「为什么不是 1.5 秒」。
        let mut t_walk = std::time::Duration::ZERO;
        let mut t_build = std::time::Duration::ZERO;
        let mut t_upsert = std::time::Duration::ZERO;

        let mut walked_roots = 0usize;
        for root in &self.roots {
            if self.is_stale() {
                return None;
            }
            let root_path = Path::new(root);
            if !root_path.is_dir() {
                // 计数而不是静默跳过：日志要能回答「为什么一条都没扫到」。
                errors.walk += 1;
                continue;
            }
            walked_roots += 1;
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
                let t0 = std::time::Instant::now();
                let Ok(walk_entry) = walk_result else {
                    errors.walk += 1;
                    continue;
                };
                // file_type() 从 readdir 的 d_type 取，零系统调用 —— 这是本阶段快的关键。
                let is_dir = walk_entry.file_type().is_dir();
                let path = walk_entry.path();
                t_walk += t0.elapsed();

                let t1 = std::time::Instant::now();
                let Some(entry) = name_only_entry(&path, is_dir, &mut errors) else {
                    continue;
                };
                t_build += t1.elapsed();
                batch.push(entry);
                if batch.len() >= BATCH_SIZE {
                    if self.is_stale() {
                        return None;
                    }
                    let t2 = std::time::Instant::now();
                    stat.merge(self.index.upsert_batch(&mut batch, self.gen));
                    t_upsert += t2.elapsed();
                }
            }
        }
        if self.is_stale() {
            return None;
        }
        let t2 = std::time::Instant::now();
        stat.merge(self.index.upsert_batch(&mut batch, self.gen));
        t_upsert += t2.elapsed();

        // 一个可遍历的根都没有：保留旧索引，绝不提交。
        //
        // 否则 commit_namespace 会把所有 seen_gen != 本轮 的条目全删（20 万条），
        // 接着 on_done 再把空索引写盘 —— 连快照一起毁掉，下次冷启动也救不回来。
        // 触发场景很现实：SD 卡未挂载、授权被撤销、用户把目录全取消。
        if walked_roots == 0 {
            crate::log_info!(
                "namespace gen={} aborted: no walkable root (skipped={})",
                self.gen,
                errors.walk
            );
            // 复位 scanning，UI 不会永远转圈；旧索引原样保留。
            self.index.abort_generation(self.gen);
            return None;
        }

        // 删除本轮没见到的条目。只删不结束扫描：元数据阶段还要继续跑。
        let removed = self.index.commit_namespace(self.gen)?;
        let total = self.index.len();
        crate::log_info!(
            "namespace breakdown: walk={}ms build={}ms upsert={}ms",
            t_walk.as_millis(),
            t_build.as_millis(),
            t_upsert.as_millis()
        );
        Some(NamespaceStat {
            upsert: stat,
            removed,
            errors_walk: errors.walk,
            errors_no_name: errors.no_name,
            elapsed_ms: started.elapsed().as_millis(),
            total,
        })
    }

    /// 阶段 2：逐条 stat 补齐 size/mtime。
    ///
    /// 用单调游标推进，每批从头接着走，不回头扫已确认的条目。
    /// 每批 stat 完就原子写 `verified_gen`，下一批自然只看到未确认的。
    fn scan_meta(&self) -> Option<MetaStat> {
        let started = std::time::Instant::now();
        let mut verified = 0usize;
        let mut failed = 0usize;
        let mut cursor = 0usize;
        loop {
            if self.is_stale() {
                return None;
            }
            let (batch, next) = self.index.unverified_batch(self.gen, cursor, META_BATCH);
            cursor = next;
            if batch.is_empty() {
                // 走到末尾。若期间有新增条目（扫描已结束，理论上不会），
                // 游标已等于长度，下一轮取不到东西自然退出。
                if cursor >= self.index.len() {
                    break;
                }
                continue;
            }
            // 每批用固定并发度并行 stat：hmdfs 上 2 线程约 1.5×，4 线程反而倒退。
            // 用固定线程数而不是 rayon：这里只需要「把一批切两半」，不值得引入依赖。
            let (ok, bad) = stat_batch(&batch, self.gen, META_PARALLELISM);
            verified += ok;
            failed += bad;
        }
        Some(MetaStat {
            verified,
            failed,
            elapsed_ms: started.elapsed().as_millis(),
        })
    }
}

/// 读一次 `symlink_metadata`，换算成 (size, mtime 秒)。
///
/// 用 `symlink_metadata` 而非 `metadata`：不跟随软链接，避免把链接目标的大小
/// 当成链接本身的大小，也避免指向不存在目标时整条失败。
pub fn read_meta(path: &str) -> Option<(u64, i64)> {
    let meta = std::fs::symlink_metadata(path).ok()?;
    let size = meta.len();
    let mtime = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    Some((size, mtime))
}

/// 并行 stat 一批条目，返回 (成功数, 失败数)。
///
/// 只在这一批持有 `Arc<FileEntry>` 引用，锁早已释放，所以 stat 期间
/// 搜索线程完全不受影响。结果用 `MetaCell::store` 无锁写回。
fn stat_batch(batch: &[Arc<FileEntry>], gen: u64, workers: usize) -> (usize, usize) {
    if batch.len() < 32 {
        // 小批量不值得开线程：创建/回收线程的成本比 stat 本身还高。
        let mut ok = 0usize;
        let mut bad = 0usize;
        for entry in batch {
            match read_meta(entry.path.as_ref()) {
                Some((size, mtime)) => {
                    entry.meta.store(size, mtime, gen);
                    ok += 1;
                }
                None => {
                    entry.meta.mark_failed(gen);
                    bad += 1;
                }
            }
        }
        return (ok, bad);
    }

    use std::sync::atomic::Ordering;
    let next = std::sync::atomic::AtomicUsize::new(0);
    let ok = std::sync::atomic::AtomicUsize::new(0);
    let bad = std::sync::atomic::AtomicUsize::new(0);
    std::thread::scope(|scope| {
        for _ in 0..workers.min(batch.len()) {
            scope.spawn(|| loop {
                let i = next.fetch_add(1, Ordering::Relaxed);
                if i >= batch.len() {
                    break;
                }
                match read_meta(batch[i].path.as_ref()) {
                    Some((size, mtime)) => {
                        batch[i].meta.store(size, mtime, gen);
                        ok.fetch_add(1, Ordering::Relaxed);
                    }
                    None => {
                        // stat 失败也要推进代际标记，否则这条永远留在未确认集合里，
                        // 每轮被重新取出、进度也永远到不了 100%。
                        batch[i].meta.mark_failed(gen);
                        bad.fetch_add(1, Ordering::Relaxed);
                    }
                }
            });
        }
    });
    (ok.into_inner(), bad.into_inner())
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

/// 构造**只有命名空间信息**的条目：name / path / name_lower / kind。
///
/// 不读 metadata —— 这是把冷启动从 38 秒降到 5 秒的关键。
/// size/mtime 由后续的元数据扫描或视口水合补齐。
///
/// 这里**不做微优化**：`to_string_lossy()` 调用两次（一次 name、一次 path）
/// 看着像浪费，但实测 build 阶段 1.9s 里主因是 208k 次堆分配 + `to_ascii_lowercase`，
/// 省掉一次 Path→OsStr 转换的收益远小于把一个本来就跨平台正确的实现改坏的风险
/// （曾经试过按 `rfind('/')` 切 name，在 Windows 上直接把整条路径当成 name）。
fn name_only_entry(path: &Path, is_dir: bool, errors: &mut ScanErrors) -> Option<FileEntry> {
    let name = match path.file_name() {
        Some(n) => n.to_string_lossy().into_owned(),
        None => {
            errors.no_name += 1;
            return None;
        }
    };
    // 空名（如根路径）不入索引，与快照解码侧的处理保持一致。
    if name.is_empty() {
        errors.no_name += 1;
        return None;
    }
    // ASCII 小写化字节长度不变，保证匹配偏移能精确映射回原文件名。
    let name_lower = name.to_ascii_lowercase();
    let kind = if is_dir {
        KIND_FOLDER
    } else {
        classify_lower(&name_lower)
    };
    Some(FileEntry::new(
        name,
        // Arc<str> 与索引的 by_path 表共享同一份字符，避免 10 万条时多存一份路径。
        Arc::from(path.to_string_lossy().as_ref()),
        name_lower,
        kind,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(tag: &str) -> std::path::PathBuf {
        use std::sync::atomic::{AtomicU64, Ordering};
        static SEQ: AtomicU64 = AtomicU64::new(0);
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("target/test-tmp")
            .join(format!(
                "scanner_{tag}_{}_{}",
                std::process::id(),
                SEQ.fetch_add(1, Ordering::Relaxed)
            ));
        std::fs::create_dir_all(&root).unwrap();
        root
    }

    #[test]
    fn name_only_entry_has_no_meta() {
        let dir = scratch("nameonly");
        let file = dir.join("Report.PDF");
        std::fs::write(&file, b"x").unwrap();

        let mut errors = ScanErrors::default();
        let e = name_only_entry(&file, false, &mut errors).unwrap();
        assert_eq!(e.name, "Report.PDF");
        assert_eq!(e.name_lower, "report.pdf", "ASCII 小写，字节长度不变");
        assert_eq!(e.name_lower.len(), e.name.len(), "长度不变是高亮对齐的前提");
        assert_eq!(e.kind, crate::file_kind::KIND_DOCUMENT);
        // 关键：构建条目时不读磁盘元数据
        assert_eq!(e.meta.load(), (0, 0));
        assert!(!e.meta.is_verified(1));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn read_meta_fills_size_and_mtime() {
        let dir = scratch("readmeta");
        let file = dir.join("a.txt");
        std::fs::write(&file, b"12345").unwrap();

        let (size, mtime) = read_meta(file.to_str().unwrap()).unwrap();
        assert_eq!(size, 5);
        assert!(mtime > 0, "mtime 应为正数秒");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn read_meta_returns_none_for_missing_path() {
        assert!(read_meta("/definitely/not/here/at/all").is_none());
    }
}
