use crate::engine::SearchEngine;
use crate::model::MatchRange;
use crate::query::{SortField, SortSpec};
use crate::query_parser::SearchMode;
use crate::treemap::{self, Metric, TopItem, TreemapResult};
use napi_derive_ohos::napi;
use napi_ohos::bindgen_prelude::*;
use std::path::{Component, Path};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::{Arc, OnceLock};

const MAX_ROOTS: usize = 256;
const MAX_EXCLUDES: usize = 1024;
const MAX_PATH_LEN: usize = 4096;
const MAX_NAME_LEN: usize = 512;
const MAX_QUERY_LEN: usize = 1024;
const MAX_SEARCH_LIMIT: usize = 2000;
const MAX_EXTS: usize = 64;

fn is_valid_abs_path(path: &str) -> bool {
    if path.is_empty() || path.len() > MAX_PATH_LEN || path.contains('\0') {
        return false;
    }
    let p = Path::new(path);
    p.is_absolute() && !p.components().any(|c| matches!(c, Component::ParentDir))
}

fn sanitize_abs_paths(paths: Vec<String>, max_count: usize) -> Vec<String> {
    paths
        .into_iter()
        .filter(|p| is_valid_abs_path(p))
        .take(max_count)
        .collect()
}

/// 校验排除名单（P3-13）：超过上限或非法名字必须显式抛错，绝不静默丢弃后让 UI 误以为“已生效”。
///
/// 选择与前端对齐的限制：最多 `MAX_EXCLUDES` = 1024 个名字；单个名字 UTF-8 字节数
/// <= `MAX_NAME_LEN` = 512；名字必须是非空单段目录名（不含 `/`、`\`、NUL）。
fn validate_exclude_names(names: Vec<String>) -> Result<Vec<String>> {
    if names.len() > MAX_EXCLUDES {
        return Err(Error::from_reason(format!(
            "exclude names limit exceeded: {} names (max {})",
            names.len(),
            MAX_EXCLUDES
        )));
    }
    let mut out = Vec::with_capacity(names.len());
    for name in names {
        if name.is_empty() {
            return Err(Error::from_reason(
                "exclude name must not be empty",
            ));
        }
        if name.len() > MAX_NAME_LEN {
            return Err(Error::from_reason(format!(
                "exclude name too long: {} bytes (max {} bytes)",
                name.len(),
                MAX_NAME_LEN
            )));
        }
        if name.contains('\0') || name.contains('/') || name.contains('\\') {
            return Err(Error::from_reason(
                "exclude name must be a single directory name without path separators",
            ));
        }
        out.push(name);
    }
    Ok(out)
}

/// 把 panic 负载转成可读文本（用于 JS 错误消息，不让 unwind 跨 FFI）。
fn panic_payload_text(payload: &(dyn std::any::Any + Send)) -> String {
    if let Some(s) = payload.downcast_ref::<&str>() {
        (*s).to_string()
    } else if let Some(s) = payload.downcast_ref::<String>() {
        s.clone()
    } else {
        "unknown panic".to_string()
    }
}

/// Task::compute / resolve 的 panic 边界：panic 转成 napi Error（Promise 拒绝 / JS 异常）。
/// 同步 `#[napi]` 导出使用宏提供的 `#[napi(catch_unwind)]`。
fn guard_panic<T>(f: impl FnOnce() -> T) -> Result<T> {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(v) => Ok(v),
        Err(payload) => {
            let detail = panic_payload_text(payload.as_ref());
            // 不记录可能含用户路径的 panic 细节；只记录事件与本机日志脱敏。
            crate::log_warn!("native task panicked");
            Err(Error::from_reason(format!("native panic: {detail}")))
        }
    }
}

fn truncate_str_utf8(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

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
    /// 本代尝试过 stat 但失败（文件已删、权限不足）。
    ///
    /// 与 `verified` 的关系：两者互斥。`verified=true` 才有可信的 size/mtime；
    /// `failed=true` 时 size/mtime 是**上次的旧值**，UI 应显示占位符而不是当成真值
    /// （否则会把「读不到」渲染成「0 B」）。
    pub failed: bool,
    pub ranges: Vec<JsMatchRange>,
}

/// 一次搜索的完整结果。
///
/// 单独包一层而不是直接返回数组，是为了把「命中总数」「是否被截断」一起带出去
/// —— 否则 UI 只能显示「200 项」，用户不知道后面还有多少。
#[napi(object)]
pub struct JsSearchResult {
    pub hits: Vec<JsSearchHit>,
    /// 命中总数，不受 limit 截断。
    pub total_matched: u32,
    /// total_matched > hits.len()，UI 据此显示「匹配 1247 个」。
    pub truncated: bool,
    /// 索引里的条目总数。
    pub count: u32,
    /// 是否仍在扫描。
    pub scanning: bool,
    /// 阶段二元数据校准是否仍在后台运行（`size:`/`dm:` 过滤时供前端提示）。
    pub calibrating: bool,
    /// 请求序号（异步搜索用于丢弃过期响应）。
    pub seq: u32,
    /// 是否因新请求到达而被分块取消。
    pub cancelled: bool,
}

#[napi(object)]
pub struct JsEngineStatus {
    /// 命名空间阶段是否仍在跑（readdir 建名字）。false 即代表名字已全、索引可搜。
    pub scanning: bool,
    /// 元数据阶段是否仍在后台跑（逐条 stat 补 size/mtime）。
    ///
    /// 与 `scanning` 分开对外：命名空间 1.5~6.4 秒就结束，元数据要 18~38 秒。
    /// 合成一个标志会让「重新扫描」在这 30 多秒里被禁用、快照也落不了盘。
    pub calibrating: bool,
    /// 本代已 stat 过的条目数。
    pub meta_done: u32,
    /// 本代元数据阶段的工作量上界。
    pub meta_total: u32,
    pub count: u32,
    /// 索引内容版本号：内容有真实变化才 +1，条目数不变时也能触发重搜。
    /// Rust 侧就是 u32，与 JS number 一一对应，不做跨语言截断。
    pub revision: u32,
    pub roots: Vec<String>,
    /// 最近一次扫描的错误摘要：成功为空串；部分失败以 `partial scan: ` 开头；
    /// 全部根不可读（旧 store 保留、revision 不推进）以 `all roots failed: ` 开头。
    pub error: String,
    /// 最近一次扫描的失败计数（目录读取失败 + 根不可读 + 文件 stat 失败）；成功为 0。
    pub failed_count: u32,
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
    /// 本代尝试过但失败（与 `verified` 互斥）；UI 据此显示占位符而非旧值。
    pub failed: bool,
    /// 条目在磁盘上已不存在（ENOENT）。文件：摘除该行；目录：整棵子树应本地移除。
    pub not_found: bool,
}

/// 画布逻辑尺寸上限：防止异常入参造成超大分配。
const MAX_TREEMAP_DIM: f64 = 16384.0;

/// 输入防御：非有限数 / 非正数直接判空，正数 clamp 到上限。
fn safe_dimensions(width: f64, height: f64) -> Option<(f32, f32)> {
    if !width.is_finite() || !height.is_finite() || width <= 0.0 || height <= 0.0 {
        return None;
    }
    Some((
        width.min(MAX_TREEMAP_DIM) as f32,
        height.min(MAX_TREEMAP_DIM) as f32,
    ))
}

#[napi(object)]
pub struct JsTreemapKindStat {
    /// SearchKinds 掩码。
    pub kind: u32,
    /// 十进制字节数字符串（不用 u64，napi-ohos 会映射成 BigInt）。
    pub bytes: String,
    pub files: u32,
}

#[napi(object)]
pub struct JsTreemapTile {
    pub id: String,
    pub name: String,
    pub path: String,
    pub parent_path: String,
    pub is_dir: bool,
    pub is_others: bool,
    pub others_count: u32,
    pub kind: u32,
    /// 十进制字节数字符串。
    pub bytes: String,
    pub files: u32,
    pub depth: u32,
    pub subdivided: bool,
    /// napi-ohos 的 object 字段只支持 f64；内部布局仍用 f32。
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
    pub has_header: bool,
    pub hx: f64,
    pub hy: f64,
    pub hw: f64,
    pub hh: f64,
}

#[napi(object)]
pub struct JsTreemapTopItem {
    pub name: String,
    pub path: String,
    pub is_dir: bool,
    pub kind: u32,
    /// 十进制字节数字符串。
    pub bytes: String,
    pub files: u32,
}

#[napi(object)]
pub struct JsTreemapResult {
    pub root_path: String,
    pub root_name: String,
    /// 十进制字节数字符串。
    pub total_bytes: String,
    pub total_files: u32,
    pub calibrating: bool,
    pub tiles: Vec<JsTreemapTile>,
    pub kind_stats: Vec<JsTreemapKindStat>,
    pub top_children: Vec<JsTreemapTopItem>,
}

fn to_u32(value: u64) -> u32 {
    u32::try_from(value).unwrap_or(u32::MAX)
}

fn empty_treemap_result(root_path: &str, calibrating: bool) -> JsTreemapResult {
    JsTreemapResult {
        root_path: root_path.to_string(),
        root_name: treemap::root_name_of(root_path),
        total_bytes: "0".to_string(),
        total_files: 0,
        calibrating,
        tiles: Vec::new(),
        kind_stats: Vec::new(),
        top_children: Vec::new(),
    }
}

fn to_js_treemap(result: TreemapResult) -> JsTreemapResult {
    JsTreemapResult {
        root_path: result.root_path,
        root_name: result.root_name,
        total_bytes: result.total_bytes.to_string(),
        total_files: to_u32(result.total_files),
        calibrating: result.calibrating,
        tiles: result
            .tiles
            .into_iter()
            .map(|tile| {
                let header = tile.header.unwrap_or_default();
                JsTreemapTile {
                    id: tile.id,
                    name: tile.name,
                    path: tile.path,
                    parent_path: tile.parent_path,
                    is_dir: tile.is_dir,
                    is_others: tile.is_others,
                    others_count: tile.others_count,
                    kind: tile.kind,
                    bytes: tile.bytes.to_string(),
                    files: to_u32(tile.files),
                    depth: tile.depth,
                    subdivided: tile.subdivided,
                    x: f64::from(tile.rect.x),
                    y: f64::from(tile.rect.y),
                    w: f64::from(tile.rect.w),
                    h: f64::from(tile.rect.h),
                    has_header: tile.header.is_some(),
                    hx: f64::from(header.x),
                    hy: f64::from(header.y),
                    hw: f64::from(header.w),
                    hh: f64::from(header.h),
                }
            })
            .collect(),
        kind_stats: result
            .kind_stats
            .into_iter()
            .map(|stat| JsTreemapKindStat {
                kind: stat.kind,
                bytes: stat.bytes.to_string(),
                files: to_u32(stat.files),
            })
            .collect(),
        top_children: result
            .top_children
            .into_iter()
            .map(|item: TopItem| JsTreemapTopItem {
                name: item.name,
                path: item.path,
                is_dir: item.is_dir,
                kind: item.kind,
                bytes: item.bytes.to_string(),
                files: to_u32(item.files),
            })
            .collect(),
    }
}

/// 空间分布：单次同步调用返回可见瓦片与摘要。所有 u64 字节数走十进制字符串。
#[napi(js_name = "computeTreemap", catch_unwind)]
pub fn compute_treemap(
    root_path: String,
    width: f64,
    height: f64,
    max_depth: u32,
    metric: u32,
) -> JsTreemapResult {
    if !root_path.is_empty() && !is_valid_abs_path(&root_path) {
        return empty_treemap_result(&root_path, false);
    }
    let Some((width, height)) = safe_dimensions(width, height) else {
        return empty_treemap_result(&root_path, false);
    };
    let result = engine().compute_treemap(
        &root_path,
        width,
        height,
        max_depth.clamp(1, 6),
        Metric::from_u32(metric),
    );
    to_js_treemap(result)
}

fn start_scan(
    roots: Vec<String>,
    exclude_names: Vec<String>,
    exclude_paths: Vec<String>,
    cache_dir: Option<String>,
    force_full: bool,
) -> Result<()> {
    let sanitized_cache = match cache_dir {
        Some(dir) if dir.is_empty() => Some(dir),
        Some(dir) if is_valid_abs_path(&dir) => Some(dir),
        Some(_) => return Err(Error::from_reason("invalid cache_dir path")),
        None => None,
    };
    let roots = sanitize_abs_paths(roots, MAX_ROOTS);
    let exclude_names = validate_exclude_names(exclude_names)?;
    let exclude_paths = sanitize_abs_paths(exclude_paths, MAX_EXCLUDES);

    let engine = engine();
    // 单把写锁内原子更新配置并启动扫描；spawn 失败转 NAPI 错误，不 panic 穿过 FFI。
    engine
        .clone()
        .update_and_start_scan(
            roots,
            exclude_names,
            exclude_paths,
            sanitized_cache,
            force_full,
        )
        .map_err(Error::from_reason)
}

/// 启动引擎。
///
/// `cache_dir` 是应用沙箱的缓存目录（**不能是 hmdfs 路径**）：
/// 快照读写放在这里，冷启动能从 6.4s 降到约 200ms。
/// 传空串等价于不启用快照，功能不受影响，只是每次都要重新遍历。
#[napi(js_name = "initEngine", catch_unwind)]
pub fn init_engine(
    roots: Vec<String>,
    exclude_names: Vec<String>,
    exclude_paths: Vec<String>,
    cache_dir: Option<String>,
    files_dir: Option<String>,
    force_full: Option<bool>,
) -> Result<()> {
    if let Some(dir) = files_dir.as_deref().filter(|d| !d.is_empty() && is_valid_abs_path(d)) {
        engine().set_frecency_dir(dir);
    }
    start_scan(
        roots,
        exclude_names,
        exclude_paths,
        cache_dir,
        force_full.unwrap_or(false),
    )
}

#[napi(js_name = "recordVisit", catch_unwind)]
pub fn record_visit(path: String, is_dir: bool) {
    if is_valid_abs_path(&path) {
        engine().clone().record_visit(&path, is_dir);
    }
}

#[napi(js_name = "setFrecencyEnabled", catch_unwind)]
pub fn set_frecency_enabled(enabled: bool) {
    engine().clone().set_frecency_enabled(enabled);
}

#[napi(js_name = "clearFrecency", catch_unwind)]
pub fn clear_frecency() {
    engine().clone().clear_frecency();
}

/// 主动通知索引层某文件或目录已被移至回收站/删除，立即从搜索与空间分布中隐藏。
#[napi(js_name = "removeIndexedPath", catch_unwind)]
pub fn remove_indexed_path(path: String, is_dir: bool) {
    if is_valid_abs_path(&path) {
        engine().remove_indexed_path(&path, is_dir);
    }
}

/// 后台常驻托盘闲置时触发：通知 OS 回收只读 `mmap` 干净页，显著降低后台 RSS。
#[napi(js_name = "trimMemory", catch_unwind)]
pub fn trim_memory() {
    engine().trim_memory();
}

#[napi(js_name = "updateScanRoots", catch_unwind)]
pub fn update_scan_roots(
    roots: Vec<String>,
    exclude_names: Vec<String>,
    exclude_paths: Vec<String>,
    force_full: Option<bool>,
) -> Result<()> {
    start_scan(
        roots,
        exclude_names,
        exclude_paths,
        None,
        force_full.unwrap_or(false),
    )
}

/// 应用退到后台时调用：把索引落盘，保证下次冷启动能秒开。
///
/// 尽力而为：失败只记日志，不向上抛错 —— 存不下来不影响任何功能。
#[napi(js_name = "flushSnapshot", catch_unwind)]
pub fn flush_snapshot() {
    engine().flush_snapshot_sync();
}

/// 懒加载目录树：只列一层子目录，blocked 已合并内置名单与用户名单。
///
/// 读目录失败（权限/IO/路径不存在）会抛出 JS 错误，让 UI 能区分“读取失败”与“空目录”。
#[napi(js_name = "listSubdirs", catch_unwind)]
pub fn list_subdirs(
    path: String,
    limit: u32,
    exclude_names: Vec<String>,
) -> Result<Vec<JsDirNode>> {
    if !is_valid_abs_path(&path) {
        return Err(Error::from_reason("invalid path"));
    }
    let limit = (limit as usize).min(crate::tree::MAX_TREE_LIMIT);
    let exclude_names = validate_exclude_names(exclude_names)?;
    let nodes = crate::tree::try_list_subdirs(&path, limit, &exclude_names).map_err(|e| {
        Error::from_reason(format!("listSubdirs failed: {:?}", e.kind()))
    })?;
    Ok(nodes
        .into_iter()
        .map(|node| JsDirNode {
            name: node.name,
            blocked: node.blocked,
        })
        .collect())
}

pub struct ListSubdirsTask {
    path: String,
    limit: usize,
    exclude_names: Vec<String>,
}

#[napi]
impl Task for ListSubdirsTask {
    type Output = Vec<JsDirNode>;
    type JsValue = Vec<JsDirNode>;

    fn compute(&mut self) -> Result<Self::Output> {
        guard_panic(|| -> Result<Vec<JsDirNode>> {
            let nodes = crate::tree::try_list_subdirs(&self.path, self.limit, &self.exclude_names)
                .map_err(|e| {
                    Error::from_reason(format!("listSubdirsAsync failed: {:?}", e.kind()))
                })?;
            Ok(nodes
                .into_iter()
                .map(|node| JsDirNode {
                    name: node.name,
                    blocked: node.blocked,
                })
                .collect())
        })?
    }

    fn resolve(&mut self, _env: Env, output: Self::Output) -> Result<Self::JsValue> {
        guard_panic(|| output)
    }
}

/// 异步懒加载目录树：在后台线程列一层子目录，避免大目录展开阻塞 UI 主线程。
#[napi(js_name = "listSubdirsAsync", catch_unwind)]
pub fn list_subdirs_async(
    path: String,
    limit: u32,
    exclude_names: Vec<String>,
) -> Result<AsyncTask<ListSubdirsTask>> {
    if !is_valid_abs_path(&path) {
        return Err(Error::from_reason("invalid path"));
    }
    let limit = (limit as usize).min(crate::tree::MAX_TREE_LIMIT);
    let exclude_names = validate_exclude_names(exclude_names)?;
    Ok(AsyncTask::new(ListSubdirsTask {
        path,
        limit,
        exclude_names,
    }))
}

/// 后缀白名单归一化。**放在跨语言边界上，不依赖调用方守约。**
///
/// 规则（刻意收紧，不兼容各种输入习惯）：
/// - 只接受**纯后缀**：`jpg` / `pdf` / `docx`
/// - **不带点、不带任何符号**（`.pdf`、`*.pdf` 都不算合法输入，会被剥掉符号后再判）
/// - 每个后缀用**空格**分隔（也接受逗号/分号，纯属容错；不主动宣传）
/// - 前后空格必然被去掉
/// - **空内容不生效**（返回空列表 = 不过滤）
/// - **大小写不敏感**（统一转小写）
///
/// 为什么还要剥 `.` / `*`：用户从文件管理器看到 `报告.pdf`，直觉上会带点。
/// 拒绝它等于让用户困惑，而清洗成本是零。清洗后如果只剩空串就丢弃。
fn normalize_exts(exts: Vec<String>) -> Vec<String> {
    let mut out: Vec<String> = Vec::with_capacity(exts.len().min(MAX_EXTS));
    for raw in exts {
        // 逐段拆：允许调用方传 `["pdf jpg"]` 或 `["pdf", "jpg"]` 两种形态。
        for piece in raw.split(|c: char| c.is_whitespace() || c == ',' || c == ';') {
            if out.len() >= MAX_EXTS {
                return out;
            }
            let s = piece
                .trim()
                .to_ascii_lowercase()
                .trim_start_matches(['*', '.'])
                .trim_end_matches('.')
                .to_string();
            if s.is_empty() {
                continue;
            }
            if !out.iter().any(|e| e == &s) {
                out.push(s);
            }
        }
    }
    out
}

/// 搜索。
///
/// `sort_field`：0=名称 1=修改时间 2=大小。
/// `exts`：后缀白名单。空/缺省 = 不过滤；畸形值在边界处被归一化。
///
/// 后缀过滤只在「找文件」时生效：目录一律不参与（`kind == KIND_FOLDER` 直接排除）。
fn build_js_search_result(
    result: crate::query::QueryResult,
    snapshot: crate::index::IndexSnapshot,
    seq: u32,
) -> JsSearchResult {
    let hits: Vec<JsSearchHit> = result
        .hits
        .into_iter()
        .map(|hit| JsSearchHit {
            name: hit.name,
            path: hit.path,
            kind: hit.kind,
            size: hit.size.to_string(),
            mtime: hit.mtime,
            verified: hit.verified,
            failed: hit.failed,
            ranges: hit
                .ranges
                .into_iter()
                .map(|r: MatchRange| JsMatchRange {
                    start: r.start as u32,
                    end: r.end as u32,
                })
                .collect(),
        })
        .collect();
    let truncated = result.total_matched > hits.len();
    JsSearchResult {
        hits,
        total_matched: u32::try_from(result.total_matched).unwrap_or(u32::MAX),
        truncated,
        count: u32::try_from(snapshot.count).unwrap_or(u32::MAX),
        scanning: snapshot.scanning,
        calibrating: snapshot.calibrating,
        seq,
        cancelled: result.cancelled,
    }
}

#[napi(js_name = "search", catch_unwind)]
pub fn search(
    query: String,
    type_mask: u32,
    limit: u32,
    sort_field: u32,
    sort_asc: bool,
    exts: Option<Vec<String>>,
    mode: Option<u32>,
    utc_offset_sec: Option<i32>,
) -> JsSearchResult {
    let spec = SortSpec::new(SortField::from_u32(sort_field), sort_asc);
    let exts: Vec<String> = normalize_exts(exts.unwrap_or_default());
    let query_str = truncate_str_utf8(&query, MAX_QUERY_LEN);
    let limit = (limit as usize).min(MAX_SEARCH_LIMIT);
    let search_mode = SearchMode::from_u32(mode.unwrap_or(0));
    let utc_off = i64::from(utc_offset_sec.unwrap_or(0));
    let (result, snapshot) = engine().search_with_mode(
        query_str,
        type_mask,
        limit,
        spec,
        &exts,
        search_mode,
        utc_off,
    );
    build_js_search_result(result, snapshot, 0)
}

pub struct SearchTask {
    query: String,
    type_mask: u32,
    limit: usize,
    spec: SortSpec,
    exts: Vec<String>,
    mode: SearchMode,
    utc_offset_sec: i64,
    seq: u32,
    /// 取消泳道：0 = 主窗，1 = 快搜。
    lane: u32,
}

#[napi]
impl Task for SearchTask {
    type Output = (crate::query::QueryResult, crate::index::IndexSnapshot);
    type JsValue = JsSearchResult;

    fn compute(&mut self) -> Result<Self::Output> {
        guard_panic(|| {
            let query_str = truncate_str_utf8(&self.query, MAX_QUERY_LEN);
            engine().search_with_seq_lane(
                query_str,
                self.type_mask,
                self.limit,
                self.spec,
                &self.exts,
                self.mode,
                self.utc_offset_sec,
                (self.seq > 0).then_some(u64::from(self.seq)),
                self.lane,
            )
        })
    }

    fn resolve(&mut self, _env: Env, output: Self::Output) -> Result<Self::JsValue> {
        guard_panic(|| build_js_search_result(output.0, output.1, self.seq))
    }
}

#[napi(js_name = "searchAsync", catch_unwind)]
#[allow(clippy::too_many_arguments)]
pub fn search_async(
    query: String,
    type_mask: u32,
    limit: u32,
    sort_field: u32,
    sort_asc: bool,
    exts: Option<Vec<String>>,
    mode: Option<u32>,
    utc_offset_sec: Option<i32>,
    search_seq: Option<u32>,
    search_lane: Option<u32>,
) -> Result<AsyncTask<SearchTask>> {
    let seq = search_seq.unwrap_or(0);
    let lane = crate::engine::normalize_search_lane(search_lane.unwrap_or(0)) as u32;
    if seq > 0 {
        engine().bump_search_seq(lane, u64::from(seq));
    }
    let task = SearchTask {
        query,
        type_mask,
        limit: (limit as usize).min(MAX_SEARCH_LIMIT),
        spec: SortSpec::new(SortField::from_u32(sort_field), sort_asc),
        exts: normalize_exts(exts.unwrap_or_default()),
        mode: SearchMode::from_u32(mode.unwrap_or(0)),
        utc_offset_sec: i64::from(utc_offset_sec.unwrap_or(0)),
        seq,
        lane,
    };
    Ok(AsyncTask::new(task))
}

pub struct RefreshDirTask {
    dir_path: String,
}

#[napi]
impl Task for RefreshDirTask {
    type Output = bool;
    type JsValue = bool;

    fn compute(&mut self) -> Result<Self::Output> {
        guard_panic(|| {
            if !is_valid_abs_path(&self.dir_path) {
                return false;
            }
            engine().refresh_dir(&self.dir_path)
        })
    }

    fn resolve(&mut self, _env: Env, output: Self::Output) -> Result<Self::JsValue> {
        guard_panic(|| output)
    }
}

#[napi(js_name = "refreshDir", catch_unwind)]
pub fn refresh_dir(dir_path: String) -> Result<AsyncTask<RefreshDirTask>> {
    Ok(AsyncTask::new(RefreshDirTask { dir_path }))
}

/// 视口水合：同步为指定 path 补齐 size/mtime。上限 64 条。
///
/// 同步而非回调：64 条 × 136µs ≈ 8.7ms，在帧预算内；且没有「回调回来时
/// 列表已经变了」的竞态，UI 只需按 path 写回。
#[napi(js_name = "hydratePaths", catch_unwind)]
pub fn hydrate_paths(mut paths: Vec<String>) -> Vec<JsFileMeta> {
    paths.truncate(crate::hydrate::HYDRATE_LIMIT);
    engine()
        .hydrate_paths(&paths)
        .into_iter()
        .map(|h| JsFileMeta {
            path: h.path,
            size: h.size.to_string(),
            mtime: h.mtime,
            verified: h.verified,
            failed: h.failed,
            not_found: h.not_found,
        })
        .collect()
}

/// 状态一次性取齐：scanning / calibrating / 进度 / count / revision 来自同一快照。
#[napi(js_name = "getStatus", catch_unwind)]
pub fn get_status() -> JsEngineStatus {
    let (snapshot, roots, error) = engine().status();
    JsEngineStatus {
        scanning: snapshot.scanning,
        calibrating: snapshot.calibrating,
        meta_done: u32::try_from(snapshot.meta_done).unwrap_or(u32::MAX),
        meta_total: u32::try_from(snapshot.meta_total).unwrap_or(u32::MAX),
        count: u32::try_from(snapshot.count).unwrap_or(u32::MAX),
        revision: snapshot.revision,
        roots,
        error,
        failed_count: snapshot.failed_count,
    }
}

#[cfg(test)]
mod tests {
    use super::normalize_exts;

    fn norm(raw: &[&str]) -> Vec<String> {
        normalize_exts(raw.iter().map(|s| s.to_string()).collect())
    }

    #[test]
    fn pure_exts_pass_through() {
        assert_eq!(norm(&["jpg"]), vec!["jpg"]);
        assert_eq!(norm(&["pdf"]), vec!["pdf"]);
        assert_eq!(norm(&["docx"]), vec!["docx"]);
    }

    #[test]
    fn case_is_insensitive() {
        assert_eq!(norm(&["PDF"]), vec!["pdf"]);
        assert_eq!(norm(&["Jpg"]), vec!["jpg"]);
        assert_eq!(norm(&["DOCX"]), vec!["docx"]);
    }

    #[test]
    fn surrounding_whitespace_is_trimmed() {
        assert_eq!(norm(&["  pdf  "]), vec!["pdf"]);
        assert_eq!(norm(&["\tjpg\n"]), vec!["jpg"]);
    }

    #[test]
    fn space_separated_in_one_string() {
        assert_eq!(norm(&["jpg pdf docx"]), vec!["jpg", "pdf", "docx"]);
        assert_eq!(norm(&["jpg  pdf"]), vec!["jpg", "pdf"]);
    }

    #[test]
    fn symbols_are_stripped_leniently() {
        // 规则上不带点，但用户习惯带，剥掉比报错好。
        assert_eq!(norm(&[".pdf"]), vec!["pdf"]);
        assert_eq!(norm(&["*.pdf"]), vec!["pdf"]);
        assert_eq!(norm(&["pdf."]), vec!["pdf"]);
    }

    #[test]
    fn empty_content_means_no_filter() {
        assert!(norm(&[]).is_empty());
        assert!(norm(&[""]).is_empty());
        assert!(norm(&["   "]).is_empty());
        assert!(norm(&[".", "*", " , "]).is_empty());
    }

    #[test]
    fn duplicates_are_collapsed() {
        assert_eq!(norm(&["pdf PDF .pdf"]), vec!["pdf"]);
    }

    #[test]
    fn order_is_preserved() {
        assert_eq!(norm(&["docx jpg pdf"]), vec!["docx", "jpg", "pdf"]);
    }

    #[test]
    fn path_validation_blocks_relative_and_traversal() {
        use super::{is_valid_abs_path, truncate_str_utf8};
        assert!(!is_valid_abs_path(""));
        assert!(!is_valid_abs_path("relative/path"));
        assert!(!is_valid_abs_path("/storage/../etc"));
        assert!(!is_valid_abs_path("/storage/a\0b"));
        #[cfg(unix)]
        assert!(is_valid_abs_path("/storage/Users/currentUser/Documents"));
        assert_eq!(truncate_str_utf8("你好世界", 7), "你好");
    }

    #[test]
    fn treemap_dimensions_reject_invalid_and_clamp_upper() {
        use super::safe_dimensions;
        assert_eq!(safe_dimensions(0.0, 100.0), None);
        assert_eq!(safe_dimensions(100.0, -1.0), None);
        assert_eq!(safe_dimensions(f64::NAN, 100.0), None);
        assert_eq!(safe_dimensions(f64::INFINITY, 100.0), None);
        assert_eq!(safe_dimensions(20_000.0, 10.0), Some((16_384.0, 10.0)));
        assert_eq!(safe_dimensions(320.0, 240.0), Some((320.0, 240.0)));
    }

    /// P3-13：排除名单越界/非法必须显式报错（不再静默丢弃）；恰好上限必须通过。
    #[test]
    fn exclude_names_are_rejected_instead_of_silently_dropped() {
        use super::{validate_exclude_names, MAX_EXCLUDES, MAX_NAME_LEN};

        assert_eq!(
            validate_exclude_names(vec!["node_modules".to_string(), "我的缓存".to_string()]).unwrap(),
            vec!["node_modules".to_string(), "我的缓存".to_string()]
        );
        let too_many: Vec<String> = (0..=MAX_EXCLUDES).map(|i| format!("n{i}")).collect();
        let err = validate_exclude_names(too_many).unwrap_err();
        assert!(
            err.reason.contains("exclude names limit exceeded"),
            "unexpected: {}",
            err.reason
        );
        let too_long = "a".repeat(MAX_NAME_LEN + 1);
        let err = validate_exclude_names(vec![too_long]).unwrap_err();
        assert!(err.reason.contains("exclude name too long"), "unexpected: {}", err.reason);
        for bad in ["", "a/b", "a\\b", "a\0b"] {
            assert!(validate_exclude_names(vec![bad.to_string()]).is_err(), "{bad:?} must be rejected");
        }
        let exact_max: Vec<String> = (0..MAX_EXCLUDES).map(|i| format!("n{i}")).collect();
        assert_eq!(validate_exclude_names(exact_max).unwrap().len(), MAX_EXCLUDES);
        let exact_len = "a".repeat(MAX_NAME_LEN);
        assert!(validate_exclude_names(vec![exact_len]).is_ok());
    }

    #[test]
    fn search_lane_normalization_maps_only_one_to_quick() {
        use crate::engine::normalize_search_lane;
        assert_eq!(normalize_search_lane(0), 0);
        assert_eq!(normalize_search_lane(1), 1);
        assert_eq!(normalize_search_lane(2), 0);
        assert_eq!(normalize_search_lane(u32::MAX), 0);
    }

    /// P1-14：Task/导出边界把 panic 转成 napi Error，绝不 unwind 穿过 FFI。
    #[test]
    fn guard_panic_converts_panic_into_error() {
        use super::guard_panic;
        assert_eq!(guard_panic(|| 42u32).unwrap(), 42);
        let err = guard_panic(|| -> u32 { panic!("boom-&str") }).unwrap_err();
        assert!(err.reason.contains("native panic: boom-&str"), "{}", err.reason);
        let err = guard_panic(|| -> u32 { panic!("boom-string {}", 7) }).unwrap_err();
        assert!(err.reason.contains("native panic: boom-string 7"), "{}", err.reason);
    }
}
