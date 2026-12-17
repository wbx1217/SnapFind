export interface MatchRange {
  start: number;
  end: number;
}

export interface SearchHit {
  name: string;
  path: string;
  kind: number;
  /** 文件大小的十进制字符串，避免 u64 跨 NAPI 变成 BigInt。 */
  size: string;
  mtime: number;
  /** 本代是否已 stat 确认过；false 表示 size/mtime 可能来自缓存或尚未读取。 */
  verified: boolean;
  /**
   * 本代尝试过但失败（文件已删、权限不足）。与 `verified` 互斥。
   * `failed=true` 时 size/mtime 是上次的旧值，UI 应显示占位符而不是真值。
   */
  failed: boolean;
  ranges: MatchRange[];
}

/**
 * 一次搜索的完整结果。
 * 包一层而不是直接返回数组，是为了把命中总数与扫描进度一起带出来。
 */
export interface SearchResult {
  hits: SearchHit[];
  /** 命中总数，不受 limit 截断。 */
  totalMatched: number;
  /** totalMatched > hits.length，用于显示「300 项（共 1247 项）」。 */
  truncated: boolean;
  /** 索引条目总数。 */
  count: number;
  /** 是否仍在扫描。 */
  scanning: boolean;
  /** 阶段二元数据校准是否仍在后台运行。 */
  calibrating: boolean;
  /** 请求序号。 */
  seq: number;
  /** 是否被新请求分块取消。 */
  cancelled: boolean;
}

/**
 * 引擎状态快照：scanning / calibrating / 进度 / count / revision 由 Rust 一次取齐。
 */
export interface EngineStatus {
  /** 命名空间阶段是否仍在跑（readdir 建名字）。false 即代表名字已全、索引可搜。 */
  scanning: boolean;
  /**
   * 元数据阶段是否仍在后台跑（逐条 stat 补 size/mtime）。
   *
   * 与 `scanning` 分开对外：命名空间 1.5~6.4 秒就结束，元数据要 18~38 秒。
   * 合成一个标志会让「重新扫描」在这 30 多秒里被禁用、快照也落不了盘。
   */
  calibrating: boolean;
  /** 本代已 stat 过的条目数（成功或失败都算）。 */
  metaDone: number;
  /** 本代元数据阶段的工作量上界。 */
  metaTotal: number;
  count: number;
  revision: number;
  roots: string[];
  /**
   * 最近一次扫描的错误摘要（成功为空串）。
   * - `partial scan: ...`：部分目录/文件失败；新 store 已提交（revision 可能推进），UI 应提示部分失败。
   * - `all roots failed: ...`：全部扫描根不可读；旧 store 原样保留且 revision 不推进，UI 不应重新搜索填充旧范围结果。
   */
  error: string;
  /** 最近一次扫描的失败计数（目录读取失败 + 根不可读 + 文件 stat 失败）；成功为 0。 */
  failedCount: number;
}

/** 目录树节点：blocked 由 Rust 合并内置黑名单与用户名单后给出。 */
export interface DirNode {
  name: string;
  blocked: boolean;
}

/** 单条元数据，供视口水合回传。 */
export interface FileMeta {
  path: string;
  /** 十进制字符串，理由同 SearchHit.size。 */
  size: string;
  mtime: number;
  /** false 表示这次 stat 失败，UI 应保留原值。 */
  verified: boolean;
  /** 本代尝试过但失败（与 verified 互斥）；UI 据此显示占位符而非旧值。 */
  failed: boolean;
  /** 条目已不存在（ENOENT）：文件摘除该行；目录应整棵子树本地移除。 */
  notFound: boolean;
}

/** 空间分布：类型构成统计。kind 为 SearchKinds 掩码，bytes 为十进制字符串。 */
export interface TreemapKindStat {
  kind: number;
  bytes: string;
  files: number;
}

/** 空间分布：一块可见瓦片。坐标是未缩放的逻辑像素。 */
export interface TreemapTile {
  id: string;
  name: string;
  path: string;
  parentPath: string;
  isDir: boolean;
  isOthers: boolean;
  othersCount: number;
  kind: number;
  bytes: string;
  files: number;
  depth: number;
  subdivided: boolean;
  x: number;
  y: number;
  w: number;
  h: number;
  hasHeader: boolean;
  hx: number;
  hy: number;
  hw: number;
  hh: number;
}

export interface TreemapTopItem {
  name: string;
  path: string;
  isDir: boolean;
  kind: number;
  bytes: string;
  files: number;
}

export interface TreemapResult {
  rootPath: string;
  rootName: string;
  totalBytes: string;
  totalFiles: number;
  calibrating: boolean;
  tiles: TreemapTile[];
  kindStats: TreemapKindStat[];
  topChildren: TreemapTopItem[];
}

export function initEngine(
  roots: string[],
  excludeNames: string[],
  excludePaths: string[],
  cacheDir?: string,
  filesDir?: string,
  forceFull?: boolean
): void;
export function flushSnapshot(): void;
export function updateScanRoots(
  roots: string[],
  excludeNames: string[],
  excludePaths: string[],
  forceFull?: boolean
): void;
export function recordVisit(path: string, isDir: boolean): void;
export function setFrecencyEnabled(enabled: boolean): void;
export function clearFrecency(): void;
export function removeIndexedPath(path: string, isDir: boolean): void;
/** 后台常驻托盘闲置时触发：通知 OS 回收只读 mmap 干净页，降低后台 RSS。 */
export function trimMemory(): void;
/**
 * 搜索。
 * @param sortField 0=名称 1=修改时间 2=大小 3=智能相关度
 * @param sortAsc 升序为 true
 */
export function search(
  query: string,
  typeMask: number,
  limit: number,
  sortField: number,
  sortAsc: boolean,
  exts?: string[],
  mode?: number,
  utcOffsetSec?: number
): SearchResult;
export function searchAsync(
  query: string,
  typeMask: number,
  limit: number,
  sortField: number,
  sortAsc: boolean,
  exts?: string[],
  mode?: number,
  utcOffsetSec?: number,
  searchSeq?: number,
  /** 取消泳道：0/缺省 = 主窗，1 = 全局快搜。各泳道独立推进取消水位，互不取消。 */
  searchLane?: number
): Promise<SearchResult>;
export function refreshDir(dirPath: string): Promise<boolean>;
/** 视口水合：同步为指定 path 补齐 size/mtime，单次上限 64 条。 */
export function hydratePaths(paths: string[]): FileMeta[];
export function getStatus(): EngineStatus;
export function listSubdirs(path: string, limit: number, excludeNames: string[]): DirNode[];
export function listSubdirsAsync(path: string, limit: number, excludeNames: string[]): Promise<DirNode[]>;
/**
 * 空间分布布局。rootPath 传空串表示「全部目录」虚拟根。
 * @param maxDepth 1..6（边界内自动 clamp）
 * @param metric 0=体积 / 1=文件数
 */
export function computeTreemap(
  rootPath: string,
  width: number,
  height: number,
  maxDepth: number,
  metric: number
): TreemapResult;

declare const engine: {
  initEngine(
    roots: string[],
    excludeNames: string[],
    excludePaths: string[],
    cacheDir?: string,
    filesDir?: string,
    forceFull?: boolean
  ): void;
  flushSnapshot(): void;
  updateScanRoots(
    roots: string[],
    excludeNames: string[],
    excludePaths: string[],
    forceFull?: boolean
  ): void;
  recordVisit(path: string, isDir: boolean): void;
  setFrecencyEnabled(enabled: boolean): void;
  clearFrecency(): void;
  removeIndexedPath(path: string, isDir: boolean): void;
  trimMemory(): void;
  search(
    query: string,
    typeMask: number,
    limit: number,
    sortField: number,
    sortAsc: boolean,
    exts?: string[],
    mode?: number,
    utcOffsetSec?: number
  ): SearchResult;
  searchAsync(
    query: string,
    typeMask: number,
    limit: number,
    sortField: number,
    sortAsc: boolean,
    exts?: string[],
    mode?: number,
    utcOffsetSec?: number,
    searchSeq?: number,
    searchLane?: number
  ): Promise<SearchResult>;
  refreshDir(dirPath: string): Promise<boolean>;
  hydratePaths(paths: string[]): FileMeta[];
  getStatus(): EngineStatus;
  listSubdirs(path: string, limit: number, excludeNames: string[]): DirNode[];
  listSubdirsAsync(path: string, limit: number, excludeNames: string[]): Promise<DirNode[]>;
  computeTreemap(
    rootPath: string,
    width: number,
    height: number,
    maxDepth: number,
    metric: number
  ): TreemapResult;
};

export default engine;
