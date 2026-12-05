import engine, { DirNode, EngineStatus, FileMeta, SearchResult } from 'libfilesearch.so';

/** 只做原生调用的薄封装，不做业务判断。 */
export class SearchEngineBridge {
  static init(
    roots: string[],
    excludeNames: string[],
    excludePaths: string[]
  ): void {
    engine.initEngine(roots, excludeNames, excludePaths);
  }

  static updateRoots(roots: string[], excludeNames: string[], excludePaths: string[]): void {
    engine.updateScanRoots(roots, excludeNames, excludePaths);
  }

  static search(
    query: string,
    typeMask: number,
    limit: number,
    sortField: number,
    sortAsc: boolean
  ): SearchResult {
    return engine.search(query, typeMask, limit, sortField, sortAsc);
  }

  /** 视口水合：同步返回，单次上限 64 条。 */
  static hydratePaths(paths: string[]): FileMeta[] {
    return engine.hydratePaths(paths);
  }

  /** 状态由 Rust 在一次读取里取齐，各字段不会出现混合时刻。 */
  static status(): EngineStatus {
    return engine.getStatus();
  }

  /** 目录树懒加载：只列一层子目录。 */
  static listSubdirs(path: string, limit: number, excludeNames: string[]): DirNode[] {
    return engine.listSubdirs(path, limit, excludeNames);
  }
}
