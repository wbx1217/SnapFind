/// Hilog 适配：Rust 的 `println!` 在 OHOS 上不进 hilog，日志会被静默丢弃。
///
/// 这里直接调 libhilog 的 `OH_LOG_Print`（NDK 公开符号，`libhilog_ndk.z.so`）。
/// 只用一个很薄的封装，不引入 `hilog_rust` 之类额外依赖。
///
/// 边界编码：domain 用 `LOG_DOMAIN`（0x4F53，与 ArkTS 侧一致），
/// level 固定 INFO(4)，type 固定 LOG_APP(0)。
///
/// 用 `#[cfg(ohos_target)]`（由 build.rs 按 `TARGET.ends_with("-ohos")` 注入）而不是 `target_os = "linux"`：
/// OHOS 目标的 `cfg(target_os)` 就是 `"linux"`，两者无法区分。若用 target_os 判断，
/// 在真正的 Linux 主机上跑 `cargo test` 会选中带 `OH_LOG_Print` 的分支，
/// 而 build.rs 只在 `TARGET.ends_with("-ohos")` 时链接 hilog → 链接失败。
#[cfg(ohos_target)]
mod platform {
    use std::ffi::CString;
    use std::os::raw::{c_char, c_int};

    pub const LOG_DOMAIN: u32 = 0x4F53;
    /// `LogType`：hilog/log.h 里 `LOG_APP = 0`。
    /// 注意不是 1 —— 传非法枚举值时 hilog 会**静默丢弃**整条日志。
    const LOG_APP: c_int = 0;
    /// `LogLevel`：DEBUG=3 / INFO=4 / WARN=5 / ERROR=6 / FATAL=7。
    const LEVEL_INFO: c_int = 4;
    const LEVEL_WARN: c_int = 5;
    #[allow(dead_code)]
    const LEVEL_ERROR: c_int = 6;

    extern "C" {
        fn OH_LOG_Print(
            type_: c_int,
            level: c_int,
            domain: u32,
            tag: *const c_char,
            fmt: *const c_char,
            ...
        ) -> c_int;
    }

    /// 打印一行。`%s` 是唯一的格式符，参数是已 `CString` 化的消息体，
    /// 避免把用户文件名里的 `%` 当成格式符（那会读错栈）。
    ///
    /// 用 `%{public}s` 而不是 `%s`：hilog 默认把参数当隐私数据打成 `<private>`，
    /// 不带 public 标记的日志在正式版本里会整段消失，调试时看不出来。
    pub fn log(level: c_int, msg: &str) {
        // 消息里的 NUL 会截断 CString，先替换掉：日志不值得为此 panic。
        let safe: String = msg.replace('\0', " ");
        let Ok(body) = CString::new(safe) else {
            return;
        };
        const TAG: &std::ffi::CStr = c"FileSearchNative";
        const FMT: &std::ffi::CStr = c"%{public}s";
        // SAFETY: TAG/FMT 为静态 NUL 结尾字面量，body 生命周期覆盖本次调用；
        // fmt 只有一个 %s，与传入的唯一参数匹配。
        unsafe {
            OH_LOG_Print(
                LOG_APP,
                level,
                LOG_DOMAIN,
                TAG.as_ptr(),
                FMT.as_ptr(),
                body.as_ptr(),
            );
        }
    }

    pub fn info(msg: &str) {
        log(LEVEL_INFO, msg);
    }

    pub fn warn(msg: &str) {
        log(LEVEL_WARN, msg);
    }

    #[allow(dead_code)]
    pub fn error(msg: &str) {
        log(LEVEL_ERROR, msg);
    }
}

#[cfg(not(ohos_target))]
mod platform {
    pub fn info(msg: &str) {
        println!("[filesearch][INFO] {msg}");
    }

    pub fn warn(msg: &str) {
        eprintln!("[filesearch][WARN] {msg}");
    }

    /// 保留 `error`/`log_error!` 供调用点使用；当前版本暂无调用点，显式豁免 dead_code。
    #[allow(dead_code)]
    pub fn error(msg: &str) {
        eprintln!("[filesearch][ERROR] {msg}");
    }
}

#[allow(unused_imports)]
pub use platform::{error, info, warn};

/// 与 `println!` 同形的便捷宏，避免每个调用点都写 `format!`。
/// 注意：所有日志消息均以 `%{public}s` 输出到 hilog，严禁传入用户路径或文件名。
#[macro_export]
macro_rules! log_info {
    ($($arg:tt)*) => {
        $crate::logging::info(&format!($($arg)*))
    };
}

#[macro_export]
macro_rules! log_warn {
    ($($arg:tt)*) => {
        $crate::logging::warn(&format!($($arg)*))
    };
}

#[allow(unused_macros)]
#[macro_export]
macro_rules! log_error {
    ($($arg:tt)*) => {
        $crate::logging::error(&format!($($arg)*))
    };
}
