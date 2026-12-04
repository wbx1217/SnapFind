export interface MatchRange {
  start: number;
  end: number;
}

export interface SearchHit {
  name: string;
  path: string;
  kind: number;
  size: string;
  mtime: number;
  ranges: MatchRange[];
}

export interface EngineStatus {
  scanning: boolean;
  count: number;
  roots: string[];
}

export interface ProgressEvent {
  scanning: boolean;
  count: number;
}

/** 目录树节点：blocked 由 Rust 合并内置黑名单与用户名单后给出。 */
export interface DirNode {
  name: string;
  blocked: boolean;
}

export function initEngine(roots: string[], excludeNames: string[], excludePaths: string[]): void;
export function updateScanRoots(roots: string[], excludeNames: string[], excludePaths: string[]): void;
export function registerProgressCallback(callback: (err: Error | null, event: ProgressEvent) => void): void;
export function search(query: string, typeMask: number, limit: number): SearchHit[];
export function getStatus(): EngineStatus;
export function notifyProgress(): void;
export function listSubdirs(path: string, limit: number, excludeNames: string[]): DirNode[];

declare const engine: {
  initEngine(roots: string[], excludeNames: string[], excludePaths: string[]): void;
  updateScanRoots(roots: string[], excludeNames: string[], excludePaths: string[]): void;
  registerProgressCallback(callback: (err: Error | null, event: ProgressEvent) => void): void;
  search(query: string, typeMask: number, limit: number): SearchHit[];
  getStatus(): EngineStatus;
  notifyProgress(): void;
  listSubdirs(path: string, limit: number, excludeNames: string[]): DirNode[];
};

export default engine;
