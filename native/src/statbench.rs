//! stat 形态基准：回答「hmdfs 上怎么 stat 最快」。
//!
//! 这是 Step 0 —— 在动 Step 2（按目录一趟过）的架构之前，必须先量清楚三件事：
//! 1. 全路径 `lstat` 与 `fstatat(dir_fd, name)` 差多少（省掉 6~12 层路径解析）；
//! 2. `statx(AT_STATX_DONT_SYNC)` 能否绕开 hmdfs 的跨设备同步（若是，可能是 10 倍级）；
//! 3. 并发度拐点在哪（模拟器上 2 线程最优是 4 核 + 抢核的结论，真机未必成立）。
//!
//! 不量就改的风险：这三个杠杆的有效性完全取决于 hmdfs 的 dentry/attr 缓存策略，
//! 猜错方向会白改一周。所以这里刻意做成「只测量、不改变生产行为」的独立模块。
//!
//! ## 怎么跑
//!
//! ```text
//! FILESEARCH_BENCH_DIR=/storage/Users/currentUser/Documents \
//!   cargo test --release --target aarch64-unknown-linux-ohos statbench -- --ignored --nocapture
//! ```
//!
//! 环境变量 `FILESEARCH_BENCH_DIR` 指向一个**真实的 hmdfs 目录**。没有它时全部用例
//! 跳过（返回 `Ok`），因此 `cargo test` 默认不会误跑。样本量用 `FILESEARCH_BENCH_LIMIT`
//! 控制（默认 4000），每个变体跑完打印一行 `BENCH <variant> <µs/次>`，直接对比即可。
//!
//! 采集的路径会先被 `readdir` 遍历一遍收集成列表，然后各变体在**同一批路径**上跑，
//! 保证可比性。第一遍的遍历顺序对 `fstatat` 变体有利（dcache 刚建立），所以额外
//! 有一个 `cold` 变体：先 `drop_caches` 做不到，就用「打乱顺序 + 隔一批再 stat」
//! 来近似冷态，量出缓存局部性带来的收益上限。

use std::path::{Path, PathBuf};
use std::time::Instant;

/// 一次测量的结果。
struct Bench {
    name: &'static str,
    count: usize,
    elapsed: std::time::Duration,
    failed: usize,
}

impl Bench {
    fn per_op_us(&self) -> f64 {
        if self.count == 0 {
            return 0.0;
        }
        self.elapsed.as_secs_f64() * 1e6 / self.count as f64
    }

    fn report(&self) {
        println!(
            "BENCH {:<28} {:>8.1} us/op  n={} failed={} total={}ms",
            self.name,
            self.per_op_us(),
            self.count,
            self.failed,
            self.elapsed.as_millis()
        );
    }
}

/// 读环境变量里的基准目录。没有就返回 `None`，让调用方跳过。
fn bench_dir() -> Option<PathBuf> {
    let raw = std::env::var("FILESEARCH_BENCH_DIR").ok()?;
    if raw.is_empty() {
        return None;
    }
    let path = PathBuf::from(raw);
    if !path.is_dir() {
        crate::log_info!("statbench: {} 不是目录，跳过", path.display());
        return None;
    }
    Some(path)
}

fn bench_limit() -> usize {
    std::env::var("FILESEARCH_BENCH_LIMIT")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(4000)
}

/// 收集基准用的路径：广度优先遍历，只收文件（目录的 stat 形态与文件不同，混在一起
/// 会让数字失真）。上限 `limit`。
fn collect_files(root: &Path, limit: usize) -> Vec<PathBuf> {
    let mut out: Vec<PathBuf> = Vec::with_capacity(limit);
    let mut queue: std::collections::VecDeque<PathBuf> = std::collections::VecDeque::new();
    queue.push_back(root.to_path_buf());
    while let Some(dir) = queue.pop_front() {
        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            if out.len() >= limit {
                return out;
            }
            let Ok(ft) = entry.file_type() else { continue };
            let path = entry.path();
            if ft.is_dir() {
                queue.push_back(path);
            } else if ft.is_file() {
                out.push(path);
            }
        }
    }
    out
}

/// 变体 1：现状。`std::fs::symlink_metadata(全路径)`。
///
/// 这是 `scanner::read_meta` 今天的做法，也是 88µs/次 的来源。
fn bench_full_path_lstat(files: &[PathBuf]) -> Bench {
    let started = Instant::now();
    let mut failed = 0usize;
    for path in files {
        if std::fs::symlink_metadata(path).is_err() {
            failed += 1;
        }
    }
    Bench {
        name: "full_path_lstat",
        count: files.len(),
        elapsed: started.elapsed(),
        failed,
    }
}

/// 变体 2：`fstatat(dir_fd, 相对名)`。
///
/// 每个目录只 open 一次，子项全部用相对文件名 stat，跳过所有祖先目录的 dentry 解析。
/// 这是 Step 2 的核心假设：省掉路径穿越 + 复用 readdir 刚建立的 dcache。
#[cfg(unix)]
fn bench_fstatat_by_dir(files: &[PathBuf]) -> Bench {
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::io::AsRawFd;

    // 按父目录分组：一个目录只 open 一次。
    let mut by_parent: std::collections::BTreeMap<&Path, Vec<&Path>> =
        std::collections::BTreeMap::new();
    for path in files {
        if let Some(parent) = path.parent() {
            by_parent.entry(parent).or_default().push(path);
        }
    }

    let started = Instant::now();
    let mut failed = 0usize;
    let mut count = 0usize;
    for (parent, children) in by_parent {
        let Ok(dir) = std::fs::File::open(parent) else {
            failed += children.len();
            continue;
        };
        let fd = dir.as_raw_fd();
        for child in children {
            let Some(name) = child.file_name() else {
                failed += 1;
                continue;
            };
            // CString 是必需的：fstatat 要 NUL 结尾的 C 字符串。
            let Ok(c_name) = std::ffi::CString::new(name.as_bytes()) else {
                failed += 1;
                continue;
            };
            let mut st: libc::stat = unsafe { std::mem::zeroed() };
            // SAFETY: fd 是刚打开的目录描述符，c_name 是有效的 NUL 结尾字符串，
            // st 是有效的可写指针。AT_SYMLINK_NOFOLLOW 与现有 symlink_metadata 语义一致。
            let rc = unsafe {
                libc::fstatat(fd, c_name.as_ptr(), &mut st, libc::AT_SYMLINK_NOFOLLOW)
            };
            if rc != 0 {
                failed += 1;
            }
            count += 1;
        }
    }
    Bench {
        name: "fstatat_dir_fd",
        count,
        elapsed: started.elapsed(),
        failed,
    }
}

/// `statx` 的自声明绑定。
///
/// `libc` crate 的 OHOS 目标没有导出 `statx`（aarch64-ohos 上 `libc::statx` /
/// `libc::STATX_SIZE` 全部不存在），但 sysroot 的 `linux/stat.h` 里有完整定义。
/// 手写绑定而不是放弃这个变体，是因为 `AT_STATX_DONT_SYNC` 恰恰是三个杠杆里
/// 最可能带来数量级差异的那一个（见模块文档）。
///
/// 安全性依据：`struct statx` 是**内核 UAPI**，布局由 `<linux/stat.h>` 固定，
/// 不随 libc 版本变化（与 `struct stat` 不同 —— 后者在 glibc/musl、32/64 位下
/// 都不一样，那才是需要 `libc` crate 的地方）。这里逐字段照抄 sysroot 的定义。
#[cfg(all(unix, target_os = "linux"))]
mod statx_ffi {
    /// `linux/stat.h`: `struct statx_timestamp { __s64 tv_sec; __u32 tv_nsec; __s32 __reserved; }`
    #[repr(C)]
    #[derive(Clone, Copy)]
    pub struct StatxTimestamp {
        pub tv_sec: i64,
        pub tv_nsec: u32,
        pub reserved: i32,
    }

    /// `linux/stat.h` 的 `struct statx`，字段顺序逐个照抄。
    ///
    /// 用 `#[repr(C)]` 且字段类型与头文件一一对应（含 `__spare0[1]` 这类填充），
    /// 因此大小与对齐必然与 C 侧一致。末尾的 `__spare3[12]` 不能省：
    /// 内核会往整个结构体写，省掉就是栈溢出。
    #[repr(C)]
    #[derive(Clone, Copy)]
    pub struct Statx {
        pub stx_mask: u32,
        pub stx_blksize: u32,
        pub stx_attributes: u64,
        pub stx_nlink: u32,
        pub stx_uid: u32,
        pub stx_gid: u32,
        pub stx_mode: u16,
        pub spare0: [u16; 1],
        pub stx_ino: u64,
        pub stx_size: u64,
        pub stx_blocks: u64,
        pub stx_attributes_mask: u64,
        pub stx_atime: StatxTimestamp,
        pub stx_btime: StatxTimestamp,
        pub stx_ctime: StatxTimestamp,
        pub stx_mtime: StatxTimestamp,
        pub stx_rdev_major: u32,
        pub stx_rdev_minor: u32,
        pub stx_dev_major: u32,
        pub stx_dev_minor: u32,
        pub stx_mnt_id: u64,
        pub spare2: u64,
        pub spare3: [u64; 12],
    }

    pub const AT_FDCWD: i32 = -100;
    pub const AT_SYMLINK_NOFOLLOW: i32 = 0x100;
    pub const AT_STATX_DONT_SYNC: i32 = 0x4000;
    pub const STATX_SIZE: u32 = 0x0000_0200;
    pub const STATX_MTIME: u32 = 0x0000_0040;

    /// 不同架构的 `__NR_statx` 系统调用号不同：
    /// - aarch64 走 asm-generic/unistd.h → 291
    /// - x86_64 走 arch/x86/entry/syscalls/syscall_64.tbl → 332（291 在 x86_64 上是 epoll_create1！）
    #[cfg(target_arch = "aarch64")]
    const SYS_STATX: libc::c_long = 291;
    #[cfg(target_arch = "x86_64")]
    const SYS_STATX: libc::c_long = 332;

    /// 直接走 `libc::syscall(SYS_STATX, ...)`：OHOS 的 musl `libc.so` 没有导出 `statx` 符号。
    pub unsafe fn statx(
        dirfd: i32,
        pathname: *const std::os::raw::c_char,
        flags: i32,
        mask: u32,
        statxbuf: *mut Statx,
    ) -> std::os::raw::c_int {
        libc::syscall(SYS_STATX, dirfd, pathname, flags, mask, statxbuf) as std::os::raw::c_int
    }
}

/// 变体 3：`statx` + `AT_STATX_DONT_SYNC`。
///
/// 只取本地缓存的元数据、不触发跨设备同步。hmdfs 是 FUSE 层，若它设了
/// `attr_timeout` 且 readdir 会预填 attr，这一条可能是数量级的差异。
/// 失败（内核/文件系统不支持）会体现在 failed 上，不 panic。
#[cfg(all(unix, target_os = "linux"))]
fn bench_statx_dont_sync(files: &[PathBuf]) -> Bench {
    use std::os::unix::ffi::OsStrExt;

    let started = Instant::now();
    let mut failed = 0usize;
    for path in files {
        let Ok(c_path) = std::ffi::CString::new(path.as_os_str().as_bytes()) else {
            failed += 1;
            continue;
        };
        let mut stx: statx_ffi::Statx = unsafe { std::mem::zeroed() };
        // SAFETY: c_path 是有效的 NUL 结尾路径，stx 是有效的可写指针且大小与内核 UAPI 一致。
        let rc = unsafe {
            statx_ffi::statx(
                statx_ffi::AT_FDCWD,
                c_path.as_ptr(),
                statx_ffi::AT_SYMLINK_NOFOLLOW | statx_ffi::AT_STATX_DONT_SYNC,
                statx_ffi::STATX_SIZE | statx_ffi::STATX_MTIME,
                &mut stx,
            )
        };
        if rc != 0 {
            failed += 1;
        }
    }
    Bench {
        name: "statx_dont_sync",
        count: files.len(),
        elapsed: started.elapsed(),
        failed,
    }
}

/// 变体 4：`statx` 但**不加** `DONT_SYNC`。
///
/// 与变体 3 配对：只差一个 flag，两者的差值就是「跨设备同步」的真实代价。
#[cfg(all(unix, target_os = "linux"))]
fn bench_statx_sync(files: &[PathBuf]) -> Bench {
    use std::os::unix::ffi::OsStrExt;

    let started = Instant::now();
    let mut failed = 0usize;
    for path in files {
        let Ok(c_path) = std::ffi::CString::new(path.as_os_str().as_bytes()) else {
            failed += 1;
            continue;
        };
        let mut stx: statx_ffi::Statx = unsafe { std::mem::zeroed() };
        // SAFETY: 同变体 3。
        let rc = unsafe {
            statx_ffi::statx(
                statx_ffi::AT_FDCWD,
                c_path.as_ptr(),
                statx_ffi::AT_SYMLINK_NOFOLLOW,
                statx_ffi::STATX_SIZE | statx_ffi::STATX_MTIME,
                &mut stx,
            )
        };
        if rc != 0 {
            failed += 1;
        }
    }
    Bench {
        name: "statx_sync",
        count: files.len(),
        elapsed: started.elapsed(),
        failed,
    }
}

/// 变体 4b：`open(dir)` + `statx(dir_fd, 相对名, AT_STATX_DONT_SYNC)` 组合形态。
///
/// 同时叠加「省路径解析」与「不触发跨设备同步」两个杠杆，测试理论最快形态。
#[cfg(all(unix, target_os = "linux"))]
fn bench_dir_fd_statx(files: &[PathBuf], dont_sync: bool) -> Bench {
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::io::AsRawFd;

    let mut by_parent: std::collections::BTreeMap<&Path, Vec<&Path>> =
        std::collections::BTreeMap::new();
    for path in files {
        if let Some(parent) = path.parent() {
            by_parent.entry(parent).or_default().push(path);
        }
    }

    let flags = if dont_sync {
        statx_ffi::AT_SYMLINK_NOFOLLOW | statx_ffi::AT_STATX_DONT_SYNC
    } else {
        statx_ffi::AT_SYMLINK_NOFOLLOW
    };

    let started = Instant::now();
    let mut failed = 0usize;
    let mut count = 0usize;
    for (parent, children) in by_parent {
        let Ok(dir) = std::fs::File::open(parent) else {
            failed += children.len();
            continue;
        };
        let fd = dir.as_raw_fd();
        for child in children {
            let Some(name) = child.file_name() else {
                failed += 1;
                continue;
            };
            let Ok(c_name) = std::ffi::CString::new(name.as_bytes()) else {
                failed += 1;
                continue;
            };
            let mut stx: statx_ffi::Statx = unsafe { std::mem::zeroed() };
            let rc = unsafe {
                statx_ffi::statx(
                    fd,
                    c_name.as_ptr(),
                    flags,
                    statx_ffi::STATX_SIZE | statx_ffi::STATX_MTIME,
                    &mut stx,
                )
            };
            if rc != 0 {
                failed += 1;
            }
            count += 1;
        }
    }
    Bench {
        name: if dont_sync {
            "dir_fd_statx_dont_sync"
        } else {
            "dir_fd_statx_sync"
        },
        count,
        elapsed: started.elapsed(),
        failed,
    }
}

/// 变体 5：并发度扫描。固定用全路径 lstat，只改线程数，量出拐点。
///
/// 模拟器上 2 线程最优是「4 核 + 要和系统服务抢」的结论；真机 8 核 + 真 hmdfs
/// 守护进程未必成立，所以必须重测。
fn bench_parallel(files: &[PathBuf], threads: usize) -> Bench {
    use std::sync::atomic::{AtomicUsize, Ordering};

    let next = AtomicUsize::new(0);
    let failed = AtomicUsize::new(0);
    let started = Instant::now();
    std::thread::scope(|scope| {
        for _ in 0..threads {
            scope.spawn(|| loop {
                let i = next.fetch_add(1, Ordering::Relaxed);
                if i >= files.len() {
                    break;
                }
                if std::fs::symlink_metadata(&files[i]).is_err() {
                    failed.fetch_add(1, Ordering::Relaxed);
                }
            });
        }
    });
    Bench {
        name: parallel_name(threads),
        count: files.len(),
        elapsed: started.elapsed(),
        failed: failed.into_inner(),
    }
}

/// 变体名的静态字符串：线程数是运行期值，但 `Bench::name` 要 `&'static str`，
/// 所以用一张固定表。
fn parallel_name(threads: usize) -> &'static str {
    match threads {
        1 => "lstat_par1",
        2 => "lstat_par2",
        4 => "lstat_par4",
        8 => "lstat_par8",
        16 => "lstat_par16",
        _ => "lstat_parN",
    }
}

/// 变体 6：冷态下界 —— 打乱顺序后再跑全路径 lstat。
///
/// 与变体 1 配对：两者只差访问顺序，差值就是「顺序访问带来的 dcache 局部性」收益。
/// 真正的冷缓存（`drop_caches`）在应用进程里做不到，这里用乱序近似。
fn bench_full_path_shuffled(files: &[PathBuf]) -> Bench {
    // 确定性打乱：不用 rand（不引入依赖），用固定种子的 LCG。
    let mut order: Vec<usize> = (0..files.len()).collect();
    let mut state: u64 = 0x9E37_79B9_7F4A_7C15;
    for i in (1..order.len()).rev() {
        state = state
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        let j = (state >> 33) as usize % (i + 1);
        order.swap(i, j);
    }

    let started = Instant::now();
    let mut failed = 0usize;
    for &i in &order {
        if std::fs::symlink_metadata(&files[i]).is_err() {
            failed += 1;
        }
    }
    Bench {
        name: "full_path_lstat_shuffled",
        count: files.len(),
        elapsed: started.elapsed(),
        failed,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 主基准。`#[ignore]` 是刻意的：它要访问真实 hmdfs 目录、耗时以秒计，
    /// 不该在默认 `cargo test` 里跑。
    #[test]
    #[ignore = "需要 FILESEARCH_BENCH_DIR 指向真实 hmdfs 目录"]
    fn stat_shape_matrix() {
        let Some(root) = bench_dir() else {
            crate::log_info!("statbench: 未设置 FILESEARCH_BENCH_DIR，跳过");
            return;
        };
        let limit = bench_limit();
        let collect_started = Instant::now();
        let files = collect_files(&root, limit);
        println!(
            "statbench: root={} files={} collect={}ms",
            root.display(),
            files.len(),
            collect_started.elapsed().as_millis()
        );
        if files.is_empty() {
            println!("statbench: 没有采到文件，跳过");
            return;
        }

        // 先跑一次预热：把 dentry/attr 缓存建立起来，让后续变体站在同一起跑线。
        // 不预热的话，第一个变体会替所有人付冷启动成本。
        let warm = bench_full_path_lstat(&files);
        println!("warmup: {:.1} us/op", warm.per_op_us());

        bench_full_path_lstat(&files).report();
        bench_full_path_shuffled(&files).report();

        #[cfg(unix)]
        bench_fstatat_by_dir(&files).report();

        #[cfg(all(unix, target_os = "linux"))]
        {
            bench_statx_sync(&files).report();
            bench_statx_dont_sync(&files).report();
            bench_dir_fd_statx(&files, false).report();
            bench_dir_fd_statx(&files, true).report();
        }

        for threads in [1usize, 2, 4, 8, 16] {
            bench_parallel(&files, threads).report();
        }

        crate::log_info!("statbench: done");
    }

    /// 冒烟：不开 `#[ignore]` 也能跑，确认采集与各变体在本地文件系统上不 panic。
    /// 用本机临时目录，只验证「不崩」，数字没有参考价值。
    #[test]
    fn variants_run_without_panicking() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("target/test-tmp");
        let _ = std::fs::create_dir_all(&root);
        let mut made: Vec<PathBuf> = Vec::new();
        for i in 0..32 {
            let p = root.join(format!("statbench_smoke_{i}.txt"));
            if std::fs::write(&p, b"x").is_ok() {
                made.push(p);
            }
        }
        assert!(!made.is_empty(), "应能造出测试文件");

        for b in [
            bench_full_path_lstat(&made),
            bench_full_path_shuffled(&made),
            bench_parallel(&made, 2),
        ] {
            assert_eq!(b.count, made.len());
            assert_eq!(b.failed, 0, "{} 不该有失败", b.name);
        }

        #[cfg(unix)]
        {
            let b = bench_fstatat_by_dir(&made);
            assert_eq!(b.count, made.len());
            assert_eq!(b.failed, 0, "fstatat 不该有失败");
        }

        // statx 在非 Linux 上没有实现，这里只在 Linux/OHOS 下断言。
        #[cfg(all(unix, target_os = "linux"))]
        {
            assert_eq!(bench_statx_sync(&made).failed, 0);
            assert_eq!(bench_statx_dont_sync(&made).failed, 0);
        }

        for p in &made {
            let _ = std::fs::remove_file(p);
        }
    }

    #[test]
    fn parallel_name_covers_measured_thread_counts() {
        for t in [1usize, 2, 4, 8, 16] {
            assert_ne!(parallel_name(t), "lstat_parN", "线程数 {t} 应有专属名字");
        }
        assert_eq!(parallel_name(3), "lstat_parN");
    }

    #[test]
    fn bench_limit_defaults_to_4000() {
        // 不设环境变量时应拿到默认值。设了的话本用例不成立，所以只在未设时断言。
        if std::env::var("FILESEARCH_BENCH_LIMIT").is_err() {
            assert_eq!(bench_limit(), 4000);
        }
    }
}
