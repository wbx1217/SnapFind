import engine, { DirNode, EngineStatus, FileMeta, SearchResult, TreemapResult } from 'libfilesearch.so';

/** 只做原生调用的薄封装，不做业务判断。 */
export class SearchEngineBridge {
  /**
   * 启动引擎。
   *
   * `cacheDir` 是应用沙箱的缓存目录（context.cacheDir）。快照读写放这里，
   * 冷启动能从数秒降到百毫秒级。传空串等价于禁用快照，功能不受影响。
   */
  static init(
    roots: string[],
    excludeNames: string[],
    excludePaths: string[],
    cacheDir: string,
    filesDir: string = '',
    forceFull: boolean = false
  ): void {
    engine.initEngine(roots, excludeNames, excludePaths, cacheDir, filesDir, forceFull);
  }

  static updateRoots(
    roots: string[],
    excludeNames: string[],
    excludePaths: string[],
    forceFull: boolean = false
  ): void {
    engine.updateScanRoots(roots, excludeNames, excludePaths, forceFull);
  }

  static recordVisit(path: string, isDir: boolean): void {
    engine.recordVisit(path, isDir);
  }

  static setFrecencyEnabled(enabled: boolean): void {
    engine.setFrecencyEnabled(enabled);
  }

  static clearFrecency(): void {
    engine.clearFrecency();
  }

  static removeIndexedPath(path: string, isDir: boolean): void {
    engine.removeIndexedPath(path, isDir);
  }

  /** 应用退到后台时调用：把索引落盘，保证下次冷启动秒开。 */
  static flushSnapshot(): void {
    engine.flushSnapshot();
  }

  static search(
    query: string,
    typeMask: number,
    limit: number,
    sortField: number,
    sortAsc: boolean,
    exts: string[],
    mode: number = 0,
    utcOffsetSec: number = 0
  ): SearchResult {
    return engine.search(query, typeMask, limit, sortField, sortAsc, exts, mode, utcOffsetSec);
  }

  static searchAsync(
    query: string,
    typeMask: number,
    limit: number,
    sortField: number,
    sortAsc: boolean,
    exts: string[],
    mode: number = 0,
    utcOffsetSec: number = 0,
    searchSeq: number = 0,
    searchLane: number = 0
  ): Promise<SearchResult> {
    // P2-02：searchSeq 的取消水位线按 lane 隔离（0=主窗，1=快搜），跨窗口互不取消。
    return engine.searchAsync(
      query,
      typeMask,
      limit,
      sortField,
      sortAsc,
      exts,
      mode,
      utcOffsetSec,
      searchSeq,
      searchLane
    );
  }

  static refreshDir(dirPath: string): Promise<boolean> {
    return engine.refreshDir(dirPath);
  }

  /** 视口水合：同步返回，单次上限 64 条。 */
  static hydratePaths(paths: string[]): FileMeta[] {
    return engine.hydratePaths(paths);
  }

  /** 状态由 Rust 在一次读取里取齐，各字段不会出现混合时刻。 */
  static status(): EngineStatus {
    return engine.getStatus();
  }

  /** 目录树懒加载：只列一层子目录（同步）。 */
  static listSubdirs(path: string, limit: number, excludeNames: string[]): DirNode[] {
    return engine.listSubdirs(path, limit, excludeNames);
  }

  /** 目录树懒加载（异步后台线程）：避免大目录展开阻塞 UI 主线程。 */
  static listSubdirsAsync(path: string, limit: number, excludeNames: string[]): Promise<DirNode[]> {
    return engine.listSubdirsAsync(path, limit, excludeNames);
  }

  /**
   * 空间分布布局：Rust 侧按扫描代次缓存聚合树，Resize / 下钻 / 切 metric 均命中缓存。
   * rootPath 传空串表示「全部目录」虚拟根；metric 0=体积 / 1=文件数。
   */
  static computeTreemap(
    rootPath: string,
    width: number,
    height: number,
    maxDepth: number,
    metric: number
  ): TreemapResult {
    return engine.computeTreemap(rootPath, width, height, maxDepth, metric);
  }

  /** 托盘闲置或退后台时通知内核回收只读 mmap 干净页。 */
  static trimMemory(): void {
    engine.trimMemory();
  }
}
