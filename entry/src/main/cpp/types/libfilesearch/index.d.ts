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
  ranges: MatchRange[];
}

/**
 * 一次性状态快照：scanning / count / revision 由 Rust 在同一把读锁里取齐。
 * revision 是 u32，与 JS number 一一对应；内容有真实变化才 +1。
 */
export interface EngineStatus {
  scanning: boolean;
  count: number;
  revision: number;
  roots: string[];
}

/** 目录树节点：blocked 由 Rust 合并内置黑名单与用户名单后给出。 */
export interface DirNode {
  name: string;
  blocked: boolean;
}

export function initEngine(roots: string[], excludeNames: string[], excludePaths: string[]): void;
export function updateScanRoots(roots: string[], excludeNames: string[], excludePaths: string[]): void;
export function search(query: string, typeMask: number, limit: number): SearchHit[];
export function getStatus(): EngineStatus;
export function listSubdirs(path: string, limit: number, excludeNames: string[]): DirNode[];

declare const engine: {
  initEngine(roots: string[], excludeNames: string[], excludePaths: string[]): void;
  updateScanRoots(roots: string[], excludeNames: string[], excludePaths: string[]): void;
  search(query: string, typeMask: number, limit: number): SearchHit[];
  getStatus(): EngineStatus;
  listSubdirs(path: string, limit: number, excludeNames: string[]): DirNode[];
};

export default engine;
