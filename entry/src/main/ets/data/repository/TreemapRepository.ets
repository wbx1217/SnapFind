import { TreemapResult } from 'libfilesearch.so';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from '../../common/constants/AppConfig';
import { SearchEngineBridge } from '../native/SearchEngineBridge';

/** 原生调用失败时的兜底：返回空结果，不把异常冒泡到渲染层。 */
function emptyTreemap(rootPath: string): TreemapResult {
  let name: string = rootPath;
  const slash: number = Math.max(rootPath.lastIndexOf('/'), rootPath.lastIndexOf('\\'));
  if (slash >= 0 && slash < rootPath.length - 1) {
    name = rootPath.substring(slash + 1);
  }
  return {
    rootPath: rootPath,
    rootName: rootPath.length === 0 ? '全部目录' : name,
    totalBytes: '0',
    totalFiles: 0,
    calibrating: false,
    tiles: [],
    kindStats: [],
    topChildren: []
  };
}

/** 仓储层：隐藏 .so 细节并统一处理原生异常；日志不输出任何路径。 */
export class TreemapRepository {
  static computeTreemap(
    rootPath: string,
    width: number,
    height: number,
    maxDepth: number,
    metric: number
  ): TreemapResult {
    try {
      return SearchEngineBridge.computeTreemap(rootPath, width, height, maxDepth, metric);
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `compute treemap failed: ${e.code}`);
      return emptyTreemap(rootPath);
    }
  }
}
