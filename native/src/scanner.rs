use crate::blacklist::is_excluded_name;
use crate::file_kind::{classify_lower, KIND_FOLDER};
use crate::index::{FileIndex, UpsertStat};
use crate::model::{split_parent_name, IndexBuilder, IndexStore};
use std::collections::HashSet;
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;

/// 热目录优先校准后，累计完成这么多条就提前推一次 revision，
/// 让默认 `SORT_MTIME` 前 200 条在 0.5 秒内先就位。
const HOT_REFRESH_THRESHOLD: usize = 2048;

/// 单个目录超过此条数时拆分成多个子任务块，防止 10 万条平铺大目录退化成单线程 + 进度条假死。
const META_DIR_CHUNK: usize = 512;

/// 目录遍历最大深度护栏：正常用户目录远小于 32 层，防止异常深层嵌套或内核视角循环。
const MAX_SCAN_DEPTH: usize = 32;

/// 后台扫描并发度：给 UI 与其他应用留出 50%~75% 的 CPU 余量。
/// 4 核模拟器 → 2 线程；8~12+ 核鸿蒙 PC → 2~3 线程（实测 hmdfs 2~3 线程已达吞吐拐点）。
fn scan_workers() -> usize {
    std::thread::available_parallelism()
        .map(|n| (n.get() / 3).clamp(2, 3))
        .unwrap_or(2)
}

/// 降低当前后台线程的调度优先级（Linux/OHOS `nice +10`）。
///
/// Linux 上 `PRIO_PROCESS` + `who=0` 只作用于当前线程（tid），且子线程通过 `clone()`
/// 自动继承该 nice 值 —— 因此 `jwalk` 的独立线程池与 `scan_meta` worker 都会自动让路给
/// 前台 UI 与其他应用，而系统空闲时仍可 100% 全速运行。沙箱禁止时静默忽略。
#[cfg(unix)]
fn lower_current_thread_priority() {
    unsafe {
        let _ = libc::setpriority(libc::PRIO_PROCESS, 0, 10);
    }
}

#[cfg(not(unix))]
fn lower_current_thread_priority() {}

/// 一次扫描任务。代数由 `FileIndex::begin_generation` 分配。
pub struct ScanJob {
    roots: Vec<String>,
    exclude_names: Vec<String>,
    exclude_paths: Vec<String>,
    index: Arc<FileIndex>,
    gen: u64,
    /// 命名空间提交后的回调（立刻落盘，防止中途退出白扫）。
    on_namespace_done: Option<Box<dyn Fn() + Send + Sync>>,
    /// 全部元数据校准完成后的回调（补落一次带真实 size/mtime 的快照）。
    on_calibration_done: Option<Box<dyn Fn() + Send + Sync>>,
}

#[derive(Default)]
struct ScanErrors {
    walk: usize,
    no_name: usize,
    non_utf8: usize,
    depth_clamped: usize,
}

pub struct NamespaceStat {
    pub upsert: UpsertStat,
    pub errors_walk: usize,
    pub errors_no_name: usize,
    pub errors_non_utf8: usize,
    pub depth_clamped: usize,
    pub elapsed_ms: u128,
    pub total: usize,
    pub dirs: usize,
    pub store: Arc<IndexStore>,
}

pub struct MetaStat {
    pub verified: usize,
    pub failed: usize,
    pub elapsed_ms: u128,
    pub dir_sort_ms: u128,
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
            on_namespace_done: None,
            on_calibration_done: None,
        }
    }

    pub fn with_callbacks(
        mut self,
        on_namespace_done: Box<dyn Fn() + Send + Sync>,
        on_calibration_done: Box<dyn Fn() + Send + Sync>,
    ) -> Self {
        self.on_namespace_done = Some(on_namespace_done);
        self.on_calibration_done = Some(on_calibration_done);
        self
    }

    pub fn spawn(self) -> std::io::Result<()> {
        std::thread::Builder::new()
            .name("filesearch-scanner".to_string())
            .spawn(move || self.run())?;
        Ok(())
    }

    fn run(self) {
        lower_current_thread_priority();
        let mut guard = ScanGuard::new(&self.index, self.gen);
        let on_ns_done = self.on_namespace_done.as_ref();
        let on_cal_done = self.on_calibration_done.as_ref();

        // 阶段 1：readdir 建紧凑命名空间（DirTable + Arena）。
        let Some(ns) = self.scan_namespace() else {
            return;
        };
        crate::log_info!(
            "namespace gen={} +{} ~{} ={} -{} dirs={} err(walk={} name={} utf8={} depth={}) => {} in {}ms",
            self.gen,
            ns.upsert.added,
            ns.upsert.updated,
            ns.upsert.unchanged,
            ns.upsert.removed,
            ns.dirs,
            ns.errors_walk,
            ns.errors_no_name,
            ns.errors_non_utf8,
            ns.depth_clamped,
            ns.total,
            ns.elapsed_ms
        );

        // 名字已全、索引可搜：立刻落一次盘，保证中途退出不白扫。
        if let Some(cb) = on_ns_done {
            cb();
        }

        // 阶段 2：按目录聚合 + 热目录优先 + `fstatat(dir_fd, rel_name)` 后台校准。
        // 全量覆盖所有目录与文件，确保新增、删除、改名及原地改写都能 100% 感知。
        let Some(meta) = self.scan_meta(&ns.store) else {
            return;
        };
        crate::log_info!(
            "meta gen={} verified={} failed={} (dir_sort={}ms) in {}ms",
            self.gen,
            meta.verified,
            meta.failed,
            meta.dir_sort_ms,
            meta.elapsed_ms
        );

        if self.index.finish_calibration(self.gen) {
            guard.finished = true;
            crate::log_info!("scan gen={} done => {} entries", self.gen, self.index.len());
            // 校准完成再补落一次快照（后台写本地沙箱 <100ms），
            // 确保下次冷启动 200ms 恢复的快照自带真实 mtime/size，默认 SORT_MTIME 首屏即准确。
            // 空索引时阶段 1 已落过空盘，不必重复写。
            if ns.total > 0 {
                if let Some(cb) = on_cal_done {
                    cb();
                }
            }
        }
    }

    #[inline]
    fn is_stale(&self) -> bool {
        self.gen != self.index.generation()
    }

    /// 阶段 1：只遍历目录树拿名字与类型，在本地 `IndexBuilder` 里零单条 malloc 构建紧凑存储，
    /// 保留旧索引的 `(size, mtime)` 草稿值，最后一次性原子切换。
    fn scan_namespace(&self) -> Option<NamespaceStat> {
        let started = std::time::Instant::now();
        let prev_store = self.index.current_store();
        let mut builder = IndexBuilder::with_capacity(prev_store.len().max(4096));

        let exclude_names: Arc<[String]> = Arc::from(self.exclude_names.clone());
        let exclude_paths: Arc<HashSet<String>> = Arc::new(
            self.exclude_paths
                .iter()
                .map(|p| normalize_exclude_path(p).to_string())
                .collect(),
        );

        let mut stat = UpsertStat::default();
        let mut errors = ScanErrors::default();
        let mut lower_scratch = String::with_capacity(128);
        let mut last_dir = String::new();
        let mut last_dir_id: u32 = u32::MAX;
        let mut last_prev_dir_id: Option<u32> = None;
        let mut walked_roots = 0usize;
        let mut seen_count = 0usize;

        let normalized_roots = dedup_roots(&self.roots);

        for root in &normalized_roots {
            if self.is_stale() {
                return None;
            }
            let root_path = Path::new(root);
            // 用 symlink_metadata 检查 root 本身：不跟随符号链接 root，与 follow_links(false) 一致。
            let is_real_dir = std::fs::symlink_metadata(root_path)
                .map(|m| m.is_dir())
                .unwrap_or(false);
            if !is_real_dir {
                errors.walk += 1;
                continue;
            }
            walked_roots += 1;
            let names = Arc::clone(&exclude_names);
            let paths = Arc::clone(&exclude_paths);
            let walk_threads = scan_workers();
            for walk_result in jwalk::WalkDir::new(root_path)
                .parallelism(jwalk::Parallelism::RayonNewPool(walk_threads))
                .max_depth(MAX_SCAN_DEPTH)
                .follow_links(false)
                .skip_hidden(true)
                .process_read_dir(move |_depth, _path, _state, children| {
                    children.retain(|child| keep_child(child, &names, &paths));
                })
                .into_iter()
            {
                seen_count += 1;
                if (seen_count & 0xFFF) == 0 && self.is_stale() {
                    return None;
                }
                let Ok(walk_entry) = walk_result else {
                    errors.walk += 1;
                    continue;
                };
                let is_dir = walk_entry.file_type().is_dir();
                if is_dir && walk_entry.depth() >= MAX_SCAN_DEPTH {
                    errors.depth_clamped += 1;
                }
                let full_path = walk_entry.path();
                // 跳过非 UTF-8 路径，避免 lossy 替换为 U+FFFD 后 fstatat 永远找不到文件。
                let Some(path_str) = full_path.to_str() else {
                    errors.non_utf8 += 1;
                    continue;
                };
                let (dir_str, name_str) = split_parent_name(path_str);
                if name_str.is_empty() {
                    errors.no_name += 1;
                    continue;
                }

                let kind = if is_dir {
                    KIND_FOLDER
                } else {
                    lower_scratch.clear();
                    lower_scratch.push_str(name_str);
                    lower_scratch.make_ascii_lowercase();
                    classify_lower(&lower_scratch)
                };

                // 连续条目大概率在同一目录下，命中缓存同时跳过新旧两张目录哈希表查找。
                let (parent_id, prev_dir_id) = if last_dir_id != u32::MAX && last_dir == dir_str {
                    (last_dir_id, last_prev_dir_id)
                } else {
                    let id = builder.intern_dir(dir_str);
                    let prev_id = if prev_store.is_empty() {
                        None
                    } else {
                        prev_store.dir_id_of(dir_str)
                    };
                    last_dir.clear();
                    last_dir.push_str(dir_str);
                    last_dir_id = id;
                    last_prev_dir_id = prev_id;
                    (id, prev_id)
                };

                // 从旧索引 O(log K) 二分继承草稿 size/mtime（仅在旧目录存在时查表）。
                let (draft_size, draft_mtime, existed_kind) = match prev_dir_id {
                    Some(pid) => match prev_store.lookup_meta_by_dir_id(pid, name_str) {
                        Some((old_kind, s, m)) => (s, m, Some(old_kind)),
                        None => (0, 0, None),
                    },
                    None => (0, 0, None),
                };

                if !builder.push_in_dir(parent_id, name_str, kind, draft_size, draft_mtime) {
                    continue;
                }
                match existed_kind {
                    Some(ok) if u32::from(ok) == kind => stat.unchanged += 1,
                    Some(_) => stat.updated += 1,
                    None => stat.added += 1,
                }
            }
        }

        if self.is_stale() {
            return None;
        }
        if walked_roots == 0 {
            crate::log_info!(
                "namespace gen={} aborted: no walkable root (skipped={})",
                self.gen,
                errors.walk
            );
            self.index.abort_generation(self.gen);
            return None;
        }

        let new_store = builder.finish();
        let total = new_store.len();
        let dirs = new_store.dir_count();
        stat.removed = prev_store
            .len()
            .saturating_sub(stat.unchanged + stat.updated);
        let changed = stat.has_changes();

        let published = self.index.commit_namespace(self.gen, new_store, changed)?;
        Some(NamespaceStat {
            upsert: stat,
            errors_walk: errors.walk,
            errors_no_name: errors.no_name,
            errors_non_utf8: errors.non_utf8,
            depth_clamped: errors.depth_clamped,
            elapsed_ms: started.elapsed().as_millis(),
            total,
            dirs,
            store: published,
        })
    }

    /// 阶段 2：按目录聚合 + 热目录优先 + `open(dir)` + `fstatat(dir_fd, rel_name)`。
    ///
    /// 实测（hmdfs 50k 文件 / 1728 目录）：
    /// - 旧版全路径 `lstat_par2`：25.22 µs/op（乱序冷态 41.49 µs/op）
    /// - 新版 `fstatat_dir_fd_par2`：7.43 µs/op（快 **3.4x ~ 5.6x**）
    fn scan_meta(&self, store: &Arc<IndexStore>) -> Option<MetaStat> {
        let started = std::time::Instant::now();
        let dir_count = store.dir_count();
        if dir_count == 0 {
            return Some(MetaStat {
                verified: 0,
                failed: 0,
                elapsed_ms: 0,
                dir_sort_ms: 0,
            });
        }

        // 并发度：4 核模拟器 2 线程，8+ 核鸿蒙 PC 2~3 线程（给 UI 与其他应用留足余量）。
        let workers = scan_workers();

        // 2a. 先并行读所有目录自身的 mtime，按最新修改降序排，让热目录最先校准。
        let sort_started = std::time::Instant::now();
        let mut dir_order: Vec<(i64, u32)> = vec![(0, 0); dir_count];
        {
            let next_dir = AtomicUsize::new(0);
            let mtimes: Vec<std::sync::atomic::AtomicI64> = (0..dir_count)
                .map(|_| std::sync::atomic::AtomicI64::new(0))
                .collect();
            std::thread::scope(|s| {
                for _ in 0..workers.min(dir_count) {
                    s.spawn(|| loop {
                        let d = next_dir.fetch_add(1, Ordering::Relaxed);
                        if d >= dir_count {
                            break;
                        }
                        if (d & 0x3F) == 0 && self.is_stale() {
                            break;
                        }
                        if let Some((_, mt)) = read_meta(store.dir_path(d as u32)) {
                            mtimes[d].store(mt, Ordering::Relaxed);
                        }
                    });
                }
            });
            if self.is_stale() {
                return None;
            }
            for (d, slot) in dir_order.iter_mut().enumerate() {
                *slot = (mtimes[d].load(Ordering::Relaxed), d as u32);
            }
            // 最近修改过的目录排最前面。
            dir_order.sort_unstable_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
        }
        let dir_sort_ms = sort_started.elapsed().as_millis();

        // 2b. 把目录按热序展平为任务块 `(dir_id, start, end)`：
        // 小目录整目录一块；大目录（如 10 万条平铺的 Documents）按 512 条切片，
        // 保证多核负载均衡、进度条平滑、以及重扫取消响应迅速。
        let mut tasks: Vec<(u32, usize, usize)> = Vec::with_capacity(dir_count);
        for &(_, dir_id) in &dir_order {
            let len = store.docs_in_dir(dir_id).len();
            if len == 0 {
                continue;
            }
            let mut start = 0usize;
            while start < len {
                let end = (start + META_DIR_CHUNK).min(len);
                tasks.push((dir_id, start, end));
                start = end;
            }
        }
        if tasks.is_empty() {
            return Some(MetaStat {
                verified: 0,
                failed: 0,
                elapsed_ms: started.elapsed().as_millis(),
                dir_sort_ms,
            });
        }

        // 常驻 worker 按热序消费任务块：每块 open 一次 dir_fd，子项零分配 `fstatat`。
        let next_idx = AtomicUsize::new(0);
        let verified = AtomicUsize::new(0);
        let failed = AtomicUsize::new(0);
        let done_acc = AtomicUsize::new(0);
        let hot_notified = AtomicBool::new(false);
        let gen = self.gen;

        std::thread::scope(|s| {
            for _ in 0..workers.min(tasks.len()) {
                s.spawn(|| loop {
                    if self.is_stale() {
                        break;
                    }
                    let pos = next_idx.fetch_add(1, Ordering::Relaxed);
                    if pos >= tasks.len() {
                        break;
                    }
                    let (dir_id, start, end) = tasks[pos];
                    let (ok, bad, total_chunk) = stat_dir_chunk(store, dir_id, start, end, gen);
                    verified.fetch_add(ok, Ordering::Relaxed);
                    failed.fetch_add(bad, Ordering::Relaxed);
                    if total_chunk > 0 {
                        self.index.advance_calibration(gen, total_chunk);
                        let acc = done_acc.fetch_add(total_chunk, Ordering::Relaxed) + total_chunk;
                        if acc >= HOT_REFRESH_THRESHOLD
                            && !hot_notified.swap(true, Ordering::AcqRel)
                        {
                            self.index.notify_hot_calibrated(gen);
                        }
                    }
                });
            }
        });

        if self.is_stale() {
            return None;
        }
        Some(MetaStat {
            verified: verified.into_inner(),
            failed: failed.into_inner(),
            elapsed_ms: started.elapsed().as_millis(),
            dir_sort_ms,
        })
    }
}

/// 扫描线程的兜底复位：`scanning` 与 `calibrating` 绝不能永久留在 true。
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

impl ScanGuard {
    fn new(index: &Arc<FileIndex>, gen: u64) -> Self {
        Self {
            index: Arc::clone(index),
            gen,
            finished: false,
        }
    }
}

/// 读一次 `symlink_metadata`，换算成 (size, mtime 秒)。
/// 1970 年前的时间保留负值，与 Unix `fstatat` 的 `st_mtime` 语义一致。
pub fn read_meta_result(path: &str) -> Result<(u64, i64), std::io::ErrorKind> {
    let meta = std::fs::symlink_metadata(path).map_err(|e| e.kind())?;
    let size = meta.len();
    let mtime = meta
        .modified()
        .ok()
        .map(|t| match t.duration_since(std::time::UNIX_EPOCH) {
            Ok(d) => d.as_secs() as i64,
            Err(e) => -(e.duration().as_secs() as i64),
        })
        .unwrap_or(0);
    Ok((size, mtime))
}

pub fn read_meta(path: &str) -> Option<(u64, i64)> {
    read_meta_result(path).ok()
}

/// 对单个目录切片 `docs[start..end]` 执行 `fstatat(dir_fd, rel_name)`（Unix/OHOS）或回退全路径 stat。
/// 若父目录无 `open` 权限（例如授权根目录自身的父目录），自动回退全路径 `read_meta`，避免误判为失败。
#[cfg(unix)]
fn stat_dir_chunk(
    store: &IndexStore,
    dir_id: u32,
    start: usize,
    end: usize,
    gen: u64,
) -> (usize, usize, usize) {
    use std::ffi::CString;
    use std::os::unix::fs::OpenOptionsExt;
    use std::os::unix::io::AsRawFd;

    let docs = &store.docs_in_dir(dir_id)[start..end];
    if docs.is_empty() {
        return (0, 0, 0);
    }
    let dir_path = store.dir_path(dir_id);
    // 带 O_DIRECTORY | O_NONBLOCK | O_NOFOLLOW 打开目录：
    // 防止路径被替换为 FIFO 阻塞或被替换为符号链接引发 TOCTOU。
    let Ok(dir_file) = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NONBLOCK | libc::O_NOFOLLOW)
        .open(dir_path)
    else {
        // 父目录打不开（如沙箱未授权根的上一级目录）：回退全路径 symlink_metadata 兜底。
        return stat_docs_fallback(store, docs, gen);
    };
    let fd = dir_file.as_raw_fd();
    let mut stack_buf = [0u8; 512];
    let mut ok = 0usize;
    let mut bad = 0usize;

    for &doc_id in docs {
        let idx = doc_id as usize;
        let cell = &store.metas[idx];
        if cell.is_attempted(gen) {
            continue;
        }
        let name_bytes = store.name(idx).as_bytes();
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        let rc = if name_bytes.len() < stack_buf.len() && !name_bytes.contains(&0) {
            stack_buf[..name_bytes.len()].copy_from_slice(name_bytes);
            stack_buf[name_bytes.len()] = 0;
            // SAFETY: fd 为有效目录描述符，stack_buf 以 NUL 结尾，st 可写。
            unsafe {
                libc::fstatat(
                    fd,
                    stack_buf.as_ptr() as *const libc::c_char,
                    &mut st,
                    libc::AT_SYMLINK_NOFOLLOW,
                )
            }
        } else if let Ok(c_name) = CString::new(name_bytes) {
            unsafe { libc::fstatat(fd, c_name.as_ptr(), &mut st, libc::AT_SYMLINK_NOFOLLOW) }
        } else {
            -1
        };

        if rc == 0 {
            let size = st.st_size.max(0) as u64;
            let mtime = st.st_mtime as i64;
            cell.store(size, mtime, gen);
            ok += 1;
        } else {
            cell.mark_failed(gen);
            bad += 1;
        }
    }
    (ok, bad, docs.len())
}

#[cfg(not(unix))]
fn stat_dir_chunk(
    store: &IndexStore,
    dir_id: u32,
    start: usize,
    end: usize,
    gen: u64,
) -> (usize, usize, usize) {
    let docs = &store.docs_in_dir(dir_id)[start..end];
    stat_docs_fallback(store, docs, gen)
}

fn stat_docs_fallback(store: &IndexStore, docs: &[u32], gen: u64) -> (usize, usize, usize) {
    let mut ok = 0usize;
    let mut bad = 0usize;
    for &doc_id in docs {
        let idx = doc_id as usize;
        let cell = &store.metas[idx];
        if cell.is_attempted(gen) {
            continue;
        }
        let full = store.full_path(idx);
        match read_meta(&full) {
            Some((size, mtime)) => {
                cell.store(size, mtime, gen);
                ok += 1;
            }
            None => {
                cell.mark_failed(gen);
                bad += 1;
            }
        }
    }
    (ok, bad, docs.len())
}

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
    let full_path = entry.path();
    let path_str = full_path.to_string_lossy();
    !exclude_paths.contains(normalize_exclude_path(path_str.as_ref()))
}

#[inline]
fn normalize_exclude_path(path: &str) -> &str {
    let trimmed = path.trim_end_matches('/');
    if trimmed.is_empty() && path.starts_with('/') {
        "/"
    } else {
        trimmed
    }
}

/// 规范化并去重扫描根目录：移除重复项和已被祖先目录覆盖的子目录，
/// 避免父子 root 同时选中时重复遍历。
fn dedup_roots(roots: &[String]) -> Vec<String> {
    let mut cleaned: Vec<String> = roots
        .iter()
        .map(|r| {
            let trimmed = r.trim_end_matches(['/', '\\']);
            if trimmed.is_empty() && r.starts_with('/') {
                "/".to_string()
            } else if trimmed.is_empty() {
                r.clone()
            } else {
                trimmed.to_string()
            }
        })
        .filter(|r| !r.is_empty())
        .collect();
    // 按长度升序，保证祖先目录排在子目录之前。
    cleaned.sort_by(|a, b| a.len().cmp(&b.len()).then_with(|| a.cmp(b)));
    let mut out: Vec<String> = Vec::with_capacity(cleaned.len());
    for cand in cleaned {
        let covered = out.iter().any(|parent| is_same_or_under(&cand, parent));
        if !covered {
            out.push(cand);
        }
    }
    out
}

#[inline]
pub(crate) fn is_same_or_under(path: &str, root: &str) -> bool {
    if path == root {
        return true;
    }
    if root == "/" {
        return path.starts_with('/');
    }
    let Some(rest) = path.strip_prefix(root) else {
        return false;
    };
    rest.starts_with('/') || rest.starts_with('\\')
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(tag: &str) -> std::path::PathBuf {
        static SEQ: AtomicUsize = AtomicUsize::new(0);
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
    fn read_meta_fills_size_and_mtime() {
        let dir = scratch("readmeta");
        let file = dir.join("a.txt");
        std::fs::write(&file, b"12345").unwrap();

        let (size, mtime) = read_meta(file.to_str().unwrap()).unwrap();
        assert_eq!(size, 5);
        assert!(mtime > 0);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn read_meta_returns_none_for_missing_path() {
        assert!(read_meta("/definitely/not/here/at/all").is_none());
    }

    /// 验证重扫能 100% 感知：新增、删除、以及「原地改写内容（size 变化但父目录 mtime 不变）」。
    #[test]
    fn rescan_detects_add_delete_and_inplace_modify() {
        let dir = scratch("changes");
        let f1 = dir.join("keep.txt");
        let f2 = dir.join("remove_me.txt");
        std::fs::write(&f1, b"123").unwrap();
        std::fs::write(&f2, b"abc").unwrap();

        let index = Arc::new(FileIndex::new());
        let root_str = dir.to_string_lossy().into_owned();

        // 第一次扫描
        let g1 = index.begin_generation();
        let job1 = ScanJob::new(vec![root_str.clone()], vec![], vec![], Arc::clone(&index), g1);
        job1.run();
        let s1 = index.current_store();
        let idx1 = s1.find_by_path(&f1.to_string_lossy()).unwrap();
        assert_eq!(s1.metas[idx1].load().0, 3);
        assert!(s1.find_by_path(&f2.to_string_lossy()).is_some());

        // 原地改写 f1（变长到 10 字节）、删除 f2、新增 f3
        std::fs::write(&f1, b"0123456789").unwrap();
        std::fs::remove_file(&f2).unwrap();
        let f3 = dir.join("added.pdf");
        std::fs::write(&f3, b"pdf!").unwrap();

        // 第二次重扫
        let g2 = index.begin_generation();
        let job2 = ScanJob::new(vec![root_str], vec![], vec![], Arc::clone(&index), g2);
        job2.run();

        let s2 = index.current_store();
        let idx1_after = s2.find_by_path(&f1.to_string_lossy()).unwrap();
        assert_eq!(s2.metas[idx1_after].load().0, 10, "原地改写后的 size 必须更新");
        assert!(s2.metas[idx1_after].is_verified(g2));
        assert!(s2.find_by_path(&f2.to_string_lossy()).is_none(), "删除的文件必须消失");
        let idx3 = s2.find_by_path(&f3.to_string_lossy()).unwrap();
        assert_eq!(s2.metas[idx3].load().0, 4, "新增文件必须被校准");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn dedup_roots_collapses_duplicates_and_nested_children() {
        let out = dedup_roots(&[
            "/a/b/c".to_string(),
            "/a/b/".to_string(),
            "/a/b".to_string(),
            "/a/bc".to_string(),
            "/x".to_string(),
        ]);
        assert_eq!(out, vec!["/x", "/a/b", "/a/bc"]);
    }
}
