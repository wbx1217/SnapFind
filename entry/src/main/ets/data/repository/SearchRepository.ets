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
  progress: 100,
  scanning: false
};

/** 仓储层：对上层隐藏 .so 细节，并统一处理原生调用失败。 */
export class SearchRepository {
  static init(
    roots: string[],
    excludeNames: string[],
    excludePaths: string[]
  ): void {
    SearchEngineBridge.init(roots, excludeNames, excludePaths);
  }

  static updateRoots(roots: string[], excludeNames: string[], excludePaths: string[]): void {
    SearchEngineBridge.updateRoots(roots, excludeNames, excludePaths);
  }

  static status(): EngineStatus {
    return SearchEngineBridge.status();
  }

  static search(
    query: string,
    typeMask: number,
    limit: number,
    order: SortOrder
  ): SearchResult {
    try {
      return SearchEngineBridge.search(query, typeMask, limit, order.field, order.asc);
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
