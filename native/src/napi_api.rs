use crate::engine::SearchEngine;
use crate::model::MatchRange;
use napi_derive_ohos::napi;
use napi_ohos::bindgen_prelude::*;
use napi_ohos::threadsafe_function::{ThreadsafeFunction, ThreadsafeFunctionCallMode};
use parking_lot::RwLock;
use std::sync::{Arc, OnceLock};

static ENGINE: OnceLock<Arc<SearchEngine>> = OnceLock::new();
static PROGRESS_CB: OnceLock<RwLock<Option<Arc<ThreadsafeFunction<ProgressEvent, ()>>>>> = OnceLock::new();

fn engine() -> &'static Arc<SearchEngine> {
    ENGINE.get_or_init(|| Arc::new(SearchEngine::new()))
}

fn progress_slot() -> &'static RwLock<Option<Arc<ThreadsafeFunction<ProgressEvent, ()>>>> {
    PROGRESS_CB.get_or_init(|| RwLock::new(None))
}

pub struct ProgressEvent {
    pub scanning: bool,
    pub count: u32,
}

impl ToNapiValue for ProgressEvent {
    unsafe fn to_napi_value(env: sys::napi_env, val: Self) -> Result<sys::napi_value> {
        let env_ref = Env::from_raw(env);
        let mut obj = Object::new(&env_ref)?;
        obj.set("scanning", val.scanning)?;
        obj.set("count", val.count)?;
        Ok(obj.value().value)
    }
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
    pub size: String,
    pub mtime: i64,
    pub ranges: Vec<JsMatchRange>,
}

#[napi(object)]
pub struct JsEngineStatus {
    pub scanning: bool,
    pub count: u32,
    pub roots: Vec<String>,
}

/// 目录树节点：命中黑名单的目录由界面置灰，不可勾选。
#[napi(object)]
pub struct JsDirNode {
    pub name: String,
    pub blocked: bool,
}

#[napi(js_name = "initEngine")]
pub fn init_engine(
    roots: Vec<String>,
    exclude_names: Vec<String>,
    exclude_paths: Vec<String>,
) -> Result<()> {
    let engine = engine();
    engine.set_roots(roots);
    engine.set_exclude_names(exclude_names);
    engine.set_exclude_paths(exclude_paths);
    engine.clone().start_scan();
    Ok(())
}

#[napi(js_name = "updateScanRoots")]
pub fn update_scan_roots(
    roots: Vec<String>,
    exclude_names: Vec<String>,
    exclude_paths: Vec<String>,
) -> Result<()> {
    let engine = engine();
    engine.set_roots(roots);
    engine.set_exclude_names(exclude_names);
    engine.set_exclude_paths(exclude_paths);
    engine.clone().start_scan();
    Ok(())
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

#[napi(js_name = "registerProgressCallback")]
pub fn register_progress_callback(
    callback: Arc<ThreadsafeFunction<ProgressEvent, ()>>,
) -> Result<()> {
    *progress_slot().write() = Some(callback);
    Ok(())
}

#[napi]
pub fn search(query: String, type_mask: u32, limit: u32) -> Vec<JsSearchHit> {
    let hits = engine().search(&query, type_mask, limit as usize);
    hits.into_iter()
        .map(|hit| JsSearchHit {
            name: hit.entry.name,
            path: hit.entry.path,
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

#[napi(js_name = "getStatus")]
pub fn get_status() -> JsEngineStatus {
    let engine = engine();
    JsEngineStatus {
        scanning: engine.is_scanning(),
        count: engine.entry_count() as u32,
        roots: engine.roots(),
    }
}


#[napi(js_name = "notifyProgress")]
pub fn notify_progress() -> Result<()> {
    let engine = engine();
    let event = ProgressEvent {
        scanning: engine.is_scanning(),
        count: engine.entry_count() as u32,
    };
    if let Some(callback) = progress_slot().read().as_ref() {
        callback.call(Ok(event), ThreadsafeFunctionCallMode::NonBlocking);
    }
    Ok(())
}
