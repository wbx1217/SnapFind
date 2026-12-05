use crate::engine::SearchEngine;
use crate::model::MatchRange;
use crate::query::{SortField, SortSpec};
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
    /// 本代是否已 stat 确认过。false 表示 size/mtime 可能来自快照或尚未读取。
    pub verified: bool,
    pub ranges: Vec<JsMatchRange>,
}

/// 一次搜索的完整结果。
///
/// 单独包一层而不是直接返回数组，是为了把「命中总数」「是否被截断」「扫描进度」
/// 一起带出去 —— 否则 UI 只能显示「300 项」，用户不知道后面还有多少。
#[napi(object)]
pub struct JsSearchResult {
    pub hits: Vec<JsSearchHit>,
    /// 命中总数，不受 limit 截断。
    pub total_matched: u32,
    /// total_matched > hits.len()，UI 据此显示「300 项（共 1247 项）」。
    pub truncated: bool,
    /// 索引里的条目总数。
    pub count: u32,
    /// 元数据已确认的比例 0~100。100 表示 size/mtime 全部是最新的。
    pub progress: u32,
    /// 是否仍在扫描。
    pub scanning: bool,
}

#[napi(object)]
pub struct JsEngineStatus {
    pub scanning: bool,
    pub count: u32,
    /// 索引内容版本号：内容有真实变化才 +1，条目数不变时也能触发重搜。
    /// Rust 侧就是 u32，与 JS number 一一对应，不做跨语言截断。
    pub revision: u32,
    /// 元数据已确认比例 0~100。
    pub progress: u32,
    pub roots: Vec<String>,
}

/// 目录树节点：命中黑名单的目录由界面置灰，不可勾选。
#[napi(object)]
pub struct JsDirNode {
    pub name: String,
    pub blocked: bool,
}

/// 单条元数据，供视口水合回传。
#[napi(object)]
pub struct JsFileMeta {
    pub path: String,
    /// 十进制字符串，理由同 `JsSearchHit::size`。
    pub size: String,
    pub mtime: i64,
    /// false 表示这次 stat 失败（文件刚被删等），UI 应保留原值。
    pub verified: bool,
}

fn start_scan(
    roots: Vec<String>,
    exclude_names: Vec<String>,
    exclude_paths: Vec<String>,
    cache_dir: Option<String>,
) -> Result<()> {
    let engine = engine();
    engine.set_roots(roots);
    engine.set_exclude_names(exclude_names);
    engine.set_exclude_paths(exclude_paths);
    if let Some(dir) = cache_dir {
        engine.set_cache_dir(dir);
    }
    // start_scan 返回 Result：spawn 失败会转成 NAPI 错误，不再 panic 穿过 FFI。
    engine.clone().start_scan().map_err(Error::from_reason)
}

/// 启动引擎。
///
/// `cache_dir` 是应用沙箱的缓存目录（**不能是 hmdfs 路径**）：
/// 快照读写放在这里，冷启动能从 6.4s 降到约 200ms。
/// 传空串等价于不启用快照，功能不受影响，只是每次都要重新遍历。
#[napi(js_name = "initEngine")]
pub fn init_engine(
    roots: Vec<String>,
    exclude_names: Vec<String>,
    exclude_paths: Vec<String>,
    cache_dir: Option<String>,
) -> Result<()> {
    start_scan(roots, exclude_names, exclude_paths, cache_dir)
}

#[napi(js_name = "updateScanRoots")]
pub fn update_scan_roots(
    roots: Vec<String>,
    exclude_names: Vec<String>,
    exclude_paths: Vec<String>,
) -> Result<()> {
    start_scan(roots, exclude_names, exclude_paths, None)
}

/// 应用退到后台时调用：把索引落盘，保证下次冷启动能秒开。
///
/// 尽力而为：失败只记日志，不向上抛错 —— 存不下来不影响任何功能。
#[napi(js_name = "flushSnapshot")]
pub fn flush_snapshot() {
    engine().clone().save_snapshot(true);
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

/// 搜索。
///
/// `sort_field`：0=名称 1=修改时间 2=大小；`sort_asc` 仅对语义有意义（数值排序也可用）。
#[napi(js_name = "search")]
pub fn search(
    query: String,
    type_mask: u32,
    limit: u32,
    sort_field: u32,
    sort_asc: bool,
) -> JsSearchResult {
    let spec = SortSpec::new(SortField::from_u32(sort_field), sort_asc);
    let result = engine().search(&query, type_mask, limit as usize, spec);
    let (verified, total) = engine().meta_progress();
    let hits: Vec<JsSearchHit> = result
        .hits
        .into_iter()
        .map(|hit| {
            let (size, mtime) = hit.entry.meta.load();
            let gen = engine().generation();
            JsSearchHit {
                name: hit.entry.name.clone(),
                // 跨语言边界必须复制一次；索引内部那份 Arc<str> 不跨出去。
                path: hit.entry.path.as_ref().to_string(),
                kind: hit.entry.kind,
                size: size.to_string(),
                mtime,
                verified: hit.entry.meta.is_verified(gen),
                ranges: hit
                    .ranges
                    .into_iter()
                    .map(|r: MatchRange| JsMatchRange {
                        start: r.start as u32,
                        end: r.end as u32,
                    })
                    .collect(),
            }
        })
        .collect();
    let truncated = result.total_matched > hits.len();
    let snapshot = engine().status().0;
    JsSearchResult {
        hits,
        total_matched: u32::try_from(result.total_matched).unwrap_or(u32::MAX),
        truncated,
        count: u32::try_from(total).unwrap_or(u32::MAX),
        progress: percent(verified, total),
        scanning: snapshot.scanning,
    }
}

/// 视口水合：同步为指定 path 补齐 size/mtime。上限 64 条。
///
/// 同步而非回调：64 条 × 136µs ≈ 8.7ms，在帧预算内；且没有「回调回来时
/// 列表已经变了」的竞态，UI 只需按 path 写回。
#[napi(js_name = "hydratePaths")]
pub fn hydrate_paths(paths: Vec<String>) -> Vec<JsFileMeta> {
    engine()
        .hydrate_paths(&paths)
        .into_iter()
        .map(|(entry, size, mtime, verified)| JsFileMeta {
            path: entry.path.as_ref().to_string(),
            size: size.to_string(),
            mtime,
            verified,
        })
        .collect()
}

/// 状态一次性取齐：scanning / count / revision / progress 来自同一快照。
#[napi(js_name = "getStatus")]
pub fn get_status() -> JsEngineStatus {
    let (snapshot, roots) = engine().status();
    let (verified, total) = engine().meta_progress();
    JsEngineStatus {
        scanning: snapshot.scanning,
        count: u32::try_from(total).unwrap_or(u32::MAX),
        revision: snapshot.revision,
        progress: percent(verified, total),
        roots,
    }
}

fn percent(part: usize, total: usize) -> u32 {
    if total == 0 {
        // 没有条目时视为完成：否则空目录会永远显示「正在校准 0%」。
        return 100;
    }
    let p = part.saturating_mul(100) / total;
    u32::try_from(p).unwrap_or(100).min(100)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn percent_handles_edge_cases() {
        assert_eq!(percent(0, 0), 100, "空索引视为已完成");
        assert_eq!(percent(0, 100), 0);
        assert_eq!(percent(50, 100), 50);
        assert_eq!(percent(100, 100), 100);
        assert_eq!(percent(1, 3), 33);
        // part > total 不应算出 >100（防御性：进度条不会撑出边界）
        assert_eq!(percent(500, 100), 100);
    }
}
