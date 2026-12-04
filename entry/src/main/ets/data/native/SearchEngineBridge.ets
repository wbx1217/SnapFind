import engine, { DirNode, EngineStatus, ProgressEvent, SearchHit } from 'libfilesearch.so';

/** 只做原生调用的薄封装，不做业务判断。 */
export class SearchEngineBridge {
  private static initialized: boolean = false;
  private static progressListener: ((event: ProgressEvent) => void) | null = null;

  static init(
    roots: string[],
    excludeNames: string[],
    excludePaths: string[],
    onProgress?: (event: ProgressEvent) => void
  ): void {
    if (!SearchEngineBridge.initialized) {
      // ThreadsafeFunction 在 JS 侧的调用签名是 (err, arg)，须剥掉 err 再转发。
      engine.registerProgressCallback((err: Error | null, event: ProgressEvent): void => {
        if (err === null && event != null && SearchEngineBridge.progressListener !== null) {
          SearchEngineBridge.progressListener(event);
        }
      });
      SearchEngineBridge.initialized = true;
    }
    SearchEngineBridge.progressListener = onProgress !== undefined ? onProgress : null;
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

  static status(): EngineStatus {
    return engine.getStatus();
  }

  static notifyProgress(): void {
    engine.notifyProgress();
  }
}
