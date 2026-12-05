import engine, { DirNode, EngineStatus, SearchHit } from 'libfilesearch.so';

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

  static listSubdirs(path: string, limit: number, excludeNames: string[]): DirNode[] {
    return engine.listSubdirs(path, limit, excludeNames);
  }

  static search(query: string, typeMask: number, limit: number): SearchHit[] {
    return engine.search(query, typeMask, limit);
  }

  /** 状态由 Rust 在一次读锁里取齐，四字段不会出现混合时刻。 */
  static status(): EngineStatus {
    return engine.getStatus();
  }
}
