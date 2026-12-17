import { EngineStatus, FileMeta, SearchResult } from 'libfilesearch.so';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from '../../common/constants/AppConfig';
import { SortOrder } from '../../common/constants/SearchKinds';
import { SearchEngineBridge } from '../native/SearchEngineBridge';

/**
 * 同步 `search` 失败时的兜底空结果工厂：每次返回全新对象，防止调用方原地修改数组污染全局兜底值。
 *
 * 注意：异步搜索（`searchAsync`，所有交互路径）失败时**不会**回退到这里 —— 失败必须保持失败，
 * 交由调用方保留旧结果并提示错误（P2-04）。`calibrating/seq/cancelled` 是 `SearchResult` 的必填字段。
 */
function emptyResult(): SearchResult {
  return {
    hits: [],
    totalMatched: 0,
    truncated: false,
    count: 0,
    scanning: false,
    calibrating: false,
    seq: 0,
    cancelled: false
  };
}

/**
 * 状态读取失败时的兜底值工厂。
 *
 * `revision: -1` 是刻意的：`observeStatus` 识别 `< 0` 为异常帧，累计连续失败后进入错误态并停止轮询，
 * 避免清零计数或破坏 `lastRevision` 基线（P2-13）。`error/failedCount` 为必填字段。
 */
function emptyStatus(): EngineStatus {
  return {
    scanning: false,
    calibrating: false,
    metaDone: 0,
    metaTotal: 0,
    count: 0,
    revision: -1,
    roots: [],
    error: '',
    failedCount: 0
  };
}

/** 仓储层：对上层隐藏 .so 细节，并统一处理原生调用失败。 */
export class SearchRepository {
  static init(
    roots: string[],
    excludeNames: string[],
    excludePaths: string[],
    cacheDir: string,
    filesDir: string = '',
    forceFull: boolean = false
  ): void {
    SearchEngineBridge.init(roots, excludeNames, excludePaths, cacheDir, filesDir, forceFull);
  }

  static updateRoots(
    roots: string[],
    excludeNames: string[],
    excludePaths: string[],
    forceFull: boolean = false
  ): void {
    SearchEngineBridge.updateRoots(roots, excludeNames, excludePaths, forceFull);
  }

  static setFrecencyEnabled(enabled: boolean): void {
    try {
      SearchEngineBridge.setFrecencyEnabled(enabled);
    } catch (_err) {
      // ignore
    }
  }

  static clearFrecency(): void {
    try {
      SearchEngineBridge.clearFrecency();
    } catch (_err) {
      // ignore
    }
  }

  /** 主动从内存索引与空间分布中移除已移入回收站的文件或目录。 */
  static removeIndexedPath(path: string, isDir: boolean): void {
    try {
      SearchEngineBridge.removeIndexedPath(path, isDir);
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(LOG_DOMAIN, LOG_TAG, `removeIndexedPath failed: ${e.code}`);
    }
  }

  /** 应用退到后台时把索引落盘。失败不影响任何功能。 */
  static flushSnapshot(): void {
    try {
      SearchEngineBridge.flushSnapshot();
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(LOG_DOMAIN, LOG_TAG, `flush snapshot failed: ${e.code}`);
    }
  }

  /** 托盘常驻闲置时释放只读 mmap 干净文件页，压低后台 RSS。 */
  static trimMemory(): void {
    try {
      SearchEngineBridge.trimMemory();
    } catch (_err) {
      // ignore
    }
  }

  /**
   * 读取引擎状态。
   *
   * 必须兜住异常：调用点在 setInterval 回调里，一旦原生抛错，
   * 异常会从 timer 回调抛出且没有任何降级路径，进度条与「索引中」全部冻结，
   * 用户只能重启应用。
   */
  static status(): EngineStatus {
    try {
      return SearchEngineBridge.status();
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `getStatus failed: ${e.code}`);
      return emptyStatus();
    }
  }

  static search(
    query: string,
    typeMask: number,
    limit: number,
    order: SortOrder,
    exts: string[],
    mode: number = 0
  ): SearchResult {
    try {
      const utcOffsetSec: number = -new Date().getTimezoneOffset() * 60;
      return SearchEngineBridge.search(
        query,
        typeMask,
        limit,
        order.field,
        order.asc,
        exts,
        mode,
        utcOffsetSec
      );
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `search failed: ${e.code}`);
      return emptyResult();
    }
  }

  static async searchAsync(
    query: string,
    typeMask: number,
    limit: number,
    order: SortOrder,
    exts: string[],
    mode: number = 0,
    searchSeq: number = 0,
    searchLane: number = 0
  ): Promise<SearchResult> {
    const utcOffsetSec: number = -new Date().getTimezoneOffset() * 60;
    try {
      return await SearchEngineBridge.searchAsync(
        query,
        typeMask,
        limit,
        order.field,
        order.asc,
        exts,
        mode,
        utcOffsetSec,
        searchSeq,
        searchLane
      );
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `searchAsync failed: ${e.code ?? 0} ${e.message ?? ''}`);
      // P2-04：原生拒绝/异常必须保持失败，绝不伪造一个「成功的空结果」。
      // 由 SearchViewModel / QuickSearchViewModel 各自 .catch 保留旧命中并提示错误。
      // ArkTS 限制（arkts-limited-throw）：只能抛出 Error 实例，不能原样抛出 BusinessError/unknown。
      if (err instanceof Error) {
        throw err;
      }
      throw new Error(`searchAsync failed: ${e.message ?? 'native error'}`);
    }
  }

  static async refreshDir(dirPath: string): Promise<boolean> {
    try {
      return await SearchEngineBridge.refreshDir(dirPath);
    } catch (_err) {
      return false;
    }
  }

  /**
   * 视口水合：同步补齐可见行的 size/mtime。
   * 失败时返回空数组，调用方保持原值即可（宁可显示旧数据，也不清空）。
   */
  static hydratePaths(paths: string[]): FileMeta[] {
    if (paths.length === 0) {
      return [];
    }
    try {
      return SearchEngineBridge.hydratePaths(paths);
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `hydrate failed: ${e.code}`);
      return [];
    }
  }
}
