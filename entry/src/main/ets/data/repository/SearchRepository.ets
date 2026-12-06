import { EngineStatus, FileMeta, SearchResult } from 'libfilesearch.so';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from '../../common/constants/AppConfig';
import { SortOrder } from '../../common/constants/SearchKinds';
import { SearchEngineBridge } from '../native/SearchEngineBridge';

/** 搜索失败时的空结果，字段与 SearchResult 对齐，避免调用方到处判空。 */
const EMPTY_RESULT: SearchResult = {
  hits: [],
  totalMatched: 0,
  truncated: false,
  count: 0,
  scanning: false
};

/**
 * 状态读取失败时的兜底值。
 *
 * `revision: -1` 是刻意的：`observeProgress` 用 `lastRevision >= 0` 判断
 * 「是否已建立基线」，返回 -1 会让下一次成功读到的 revision 走「有变化」分支重查，
 * 而不是被误判成「没变化」而永远不刷新。
 */
const EMPTY_STATUS: EngineStatus = {
  scanning: false,
  calibrating: false,
  metaDone: 0,
  metaTotal: 0,
  count: 0,
  revision: -1,
  roots: []
};

/** 仓储层：对上层隐藏 .so 细节，并统一处理原生调用失败。 */
export class SearchRepository {
  static init(
    roots: string[],
    excludeNames: string[],
    excludePaths: string[],
    cacheDir: string
  ): void {
    SearchEngineBridge.init(roots, excludeNames, excludePaths, cacheDir);
  }

  static updateRoots(roots: string[], excludeNames: string[], excludePaths: string[]): void {
    SearchEngineBridge.updateRoots(roots, excludeNames, excludePaths);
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
      return EMPTY_STATUS;
    }
  }

  static search(
    query: string,
    typeMask: number,
    limit: number,
    order: SortOrder,
    exts: string[]
  ): SearchResult {
    try {
      return SearchEngineBridge.search(query, typeMask, limit, order.field, order.asc, exts);
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `search failed: ${e.code}`);
      return EMPTY_RESULT;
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
