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
  /** 元数据已确认比例 0~100。 */
  progress: number;
  /** 是否仍在扫描。 */
  scanning: boolean;
}

/**
 * 引擎状态快照：scanning / count / revision / progress 由 Rust 一次取齐。
 */
export interface EngineStatus {
  scanning: boolean;
  count: number;
  revision: number;
  /** 元数据已确认比例 0~100。 */
  progress: number;
  roots: string[];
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
}

export function initEngine(roots: string[], excludeNames: string[], excludePaths: string[], cacheDir: string): void;
export function flushSnapshot(): void;
export function updateScanRoots(roots: string[], excludeNames: string[], excludePaths: string[]): void;
/**
 * 搜索。
 * @param sortField 0=名称 1=修改时间 2=大小
 * @param sortAsc 升序为 true
 */
export function search(
  query: string,
  typeMask: number,
  limit: number,
  sortField: number,
  sortAsc: boolean
): SearchResult;
/** 视口水合：同步为指定 path 补齐 size/mtime，单次上限 64 条。 */
export function hydratePaths(paths: string[]): FileMeta[];
export function getStatus(): EngineStatus;
export function listSubdirs(path: string, limit: number, excludeNames: string[]): DirNode[];

declare const engine: {
  initEngine(roots: string[], excludeNames: string[], excludePaths: string[], cacheDir: string): void;
  flushSnapshot(): void;
  updateScanRoots(roots: string[], excludeNames: string[], excludePaths: string[]): void;
  search(
    query: string,
    typeMask: number,
    limit: number,
    sortField: number,
    sortAsc: boolean
  ): SearchResult;
  hydratePaths(paths: string[]): FileMeta[];
  getStatus(): EngineStatus;
  listSubdirs(path: string, limit: number, excludeNames: string[]): DirNode[];
};

export default engine;
