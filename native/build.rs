fn main() {
    napi_build_ohos::setup();

    // 声明自定义 cfg：不做这一步，clippy 的 check-cfg 会报 unexpected_cfgs。
    println!("cargo:rustc-check-cfg=cfg(ohos_target)");

    // hilog 是 OHOS 的公开 NDK 能力，但默认不会自动链接：
    // 只声明 `extern "C" fn OH_LOG_Print` 会让它留在 UND 符号表里，
    // 而 .so 的 NEEDED 里没有 libhilog_ndk.z.so —— dlopen 时解析失败，
    // 整个 .so 加载不起来，NAPI 全部失效（表现为「应用能开，但搜不到任何文件」）。
    //
    // 用 target triple 判断而不是 target_os：ohos 目标的 cfg(target_os) 是 "linux"，
    // 与真正的 linux 目标无法区分，会在本机 cargo test 时去找不存在的库。
    let target = std::env::var("TARGET").unwrap_or_default();
    if target.ends_with("-ohos") {
        println!("cargo:rustc-link-lib=dylib=hilog_ndk.z");
        // 自定义 cfg 给 logging.rs 选实现：ohos 目标没有独立的 target_os/target_env
        // 可以区分，只能自己打标记。
        println!("cargo:rustc-cfg=ohos_target");
    }
    println!("cargo:rerun-if-changed=build.rs");
}
