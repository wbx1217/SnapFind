import { EngineStatus, ProgressEvent, SearchHit } from 'libfilesearch.so';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from '../../common/constants/AppConfig';
import { SearchEngineBridge } from '../native/SearchEngineBridge';

/** 仓储层：对上层隐藏 .so 细节，并统一处理原生调用失败。 */
export class SearchRepository {
  static init(
    roots: string[],
    excludeNames: string[],
    excludePaths: string[],
    onProgress?: (event: ProgressEvent) => void
  ): void {
    SearchEngineBridge.init(roots, excludeNames, excludePaths, onProgress);
  }

  static updateRoots(roots: string[], excludeNames: string[], excludePaths: string[]): void {
    SearchEngineBridge.updateRoots(roots, excludeNames, excludePaths);
  }

  static status(): EngineStatus {
    return SearchEngineBridge.status();
  }

  static search(query: string, typeMask: number, limit: number): SearchHit[] {
    try {
      return SearchEngineBridge.search(query, typeMask, limit);
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `search failed: ${e.code}`);
      return [];
    }
  }
}
