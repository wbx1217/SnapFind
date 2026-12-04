import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from '../../common/constants/AppConfig';
import { SearchEngineBridge } from '../native/SearchEngineBridge';
import { DirNode } from '../model/DirNode';

/** 目录树数据来源：一次只取一层，避免整棵树预加载。 */
export class DirectoryTreeRepository {
  static readonly PAGE_LIMIT: number = 500;

  /** 列一层子目录；读不到时返回空数组，由上层显示为空目录而不是崩溃。 */
  static listDirs(path: string, excludeNames: string[]): DirNode[] {
    try {
      return SearchEngineBridge.listSubdirs(path, DirectoryTreeRepository.PAGE_LIMIT, excludeNames);
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `listSubdirs failed: ${e.code}`);
      return [];
    }
  }
}
