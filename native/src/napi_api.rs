use crate::engine::SearchEngine;
use crate::model::MatchRange;
use napi_derive_ohos::napi;
use napi_ohos::bindgen_prelude::*;
use std::sync::{Arc, OnceLock};

static ENGINE: OnceLock<Arc<SearchEngine>> = OnceLock::new();

fn engine() -> &'static Arc<SearchEngine> {
    ENGINE.get_or_init(|| Arc::new(SearchEngine::new()))
}

#[napi(object)]
pub struct JsMatchRange {
    pub start: u32,
    pub end: u32,
}

#[napi(object)]
pub struct JsSearchHit {
    pub name: String,
    pub path: String,
    pub kind: u32,
    /// 文件大小的十进制字符串。不用 u64：napi-ohos 会把 u64 映射成 JS BigInt，
    /// 与 ArkTS 侧 `formatSize(size: string)` 的 number 语义不兼容。
    pub size: String,
    pub mtime: i64,
    pub ranges: Vec<JsMatchRange>,
}

#[napi(object)]
pub struct JsEngineStatus {
    pub scanning: bool,
    pub count: u32,
    /// 索引内容版本号：内容有真实变化才 +1，条目数不变时也能触发重搜。
    /// Rust 侧就是 u32，与 JS number 一一对应，不做跨语言截断。
    pub revision: u32,
    pub roots: Vec<String>,
}

/// 目录树节点：命中黑名单的目录由界面置灰，不可勾选。
#[napi(object)]
pub struct JsDirNode {
    pub name: String,
    pub blocked: bool,
}

fn start_scan(
    roots: Vec<String>,
    exclude_names: Vec<String>,
    exclude_paths: Vec<String>,
) -> Result<()> {
    let engine = engine();
    engine.set_roots(roots);
    engine.set_exclude_names(exclude_names);
    engine.set_exclude_paths(exclude_paths);
    // start_scan 现在返回 Result：spawn 失败会转成 NAPI 错误，不再 panic 穿过 FFI。
    engine.clone().start_scan().map_err(Error::from_reason)
}

#[napi(js_name = "initEngine")]
pub fn init_engine(
    roots: Vec<String>,
    exclude_names: Vec<String>,
    exclude_paths: Vec<String>,
) -> Result<()> {
    start_scan(roots, exclude_names, exclude_paths)
}

#[napi(js_name = "updateScanRoots")]
pub fn update_scan_roots(
    roots: Vec<String>,
    exclude_names: Vec<String>,
    exclude_paths: Vec<String>,
) -> Result<()> {
    start_scan(roots, exclude_names, exclude_paths)
}

/// 懒加载目录树：只列一层子目录，blocked 已合并内置名单与用户名单。
#[napi(js_name = "listSubdirs")]
pub fn list_subdirs(path: String, limit: u32, exclude_names: Vec<String>) -> Vec<JsDirNode> {
    crate::tree::list_subdirs(&path, limit as usize, &exclude_names)
        .into_iter()
        .map(|node| JsDirNode {
            name: node.name,
            blocked: node.blocked,
        })
        .collect()
}

#[napi]
pub fn search(query: String, type_mask: u32, limit: u32) -> Vec<JsSearchHit> {
    let hits = engine().search(&query, type_mask, limit as usize);
    hits.into_iter()
        .map(|hit| JsSearchHit {
            name: hit.entry.name.clone(),
            // 跨语言边界必须复制一次；索引内部那份 Arc<str> 不跨出去。
            path: hit.entry.path.as_ref().to_string(),
            kind: hit.entry.kind,
            size: hit.entry.size.to_string(),
            mtime: hit.entry.mtime,
            ranges: hit
                .ranges
                .into_iter()
                .map(|r: MatchRange| JsMatchRange {
                    start: r.start as u32,
                    end: r.end as u32,
                })
                .collect(),
        })
        .collect()
}

/// 状态一次性取齐：`scanning` / `count` / `revision` 来自同一把读锁的快照，
/// 不会返回「取自不同时刻」的混合状态。
#[napi(js_name = "getStatus")]
pub fn get_status() -> JsEngineStatus {
    let (snapshot, roots) = engine().status();
    JsEngineStatus {
        scanning: snapshot.scanning,
        count: u32::try_from(snapshot.count).unwrap_or(u32::MAX),
        revision: snapshot.revision,
        roots,
    }
}
