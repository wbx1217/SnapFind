import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from '../../common/constants/AppConfig';
import { SearchEngineBridge } from '../native/SearchEngineBridge';
import { DirNode } from '../model/DirNode';

/**
 * 列一层子目录的结果：必须把「读取失败」与「空目录」分开。
 * 旧实现 catch 后返回 `[]`，ViewModel 会把无权访问/目录已删除当成空目录并 `loaded=true`，
 * 用户既看不到失败提示也没有重试入口（P2-35）。
 */
export interface DirListResult {
  ok: boolean;
  dirs: DirNode[];
  /** 失败时的原生错误码（0 表示成功；-1 表示非 BusinessError 的未知异常）。 */
  errorCode: number;
}

/** 目录树数据来源：一次只取一层，避免整棵树预加载。 */
export class DirectoryTreeRepository {
  static readonly PAGE_LIMIT: number = 500;

  /**
   * 同步列一层子目录；多取 1 条用于准确判断是否真正超过 PAGE_LIMIT（避免恰好 500 项误报）。
   * 失败时返回 `ok=false`（日志只记错误码，不记路径），由上层显示错误态与重试入口。
   */
  static listDirs(path: string, excludeNames: string[]): DirListResult {
    try {
      const dirs: DirNode[] = SearchEngineBridge.listSubdirs(
        path, DirectoryTreeRepository.PAGE_LIMIT + 1, excludeNames);
      return { ok: true, dirs: dirs, errorCode: 0 };
    } catch (err) {
      const e = err as BusinessError;
      const code: number = typeof e.code === 'number' && Number.isFinite(e.code) ? e.code : -1;
      hilog.error(LOG_DOMAIN, LOG_TAG, `listSubdirs failed: code=${code}`);
      return { ok: false, dirs: [], errorCode: code };
    }
  }

  /**
   * 异步列一层子目录（Rust 后台线程执行，不阻塞 UI 主线程）。
   * 多取 1 条用于准确判断是否真正超过 PAGE_LIMIT；失败时返回 `ok=false`（日志只记错误码，不记路径）。
   */
  static async listDirsAsync(path: string, excludeNames: string[]): Promise<DirListResult> {
    try {
      const dirs: DirNode[] = await SearchEngineBridge.listSubdirsAsync(
        path, DirectoryTreeRepository.PAGE_LIMIT + 1, excludeNames);
      return { ok: true, dirs: dirs, errorCode: 0 };
    } catch (err) {
      const e = err as BusinessError;
      const code: number = typeof e.code === 'number' && Number.isFinite(e.code) ? e.code : -1;
      hilog.error(LOG_DOMAIN, LOG_TAG, `listSubdirsAsync failed: code=${code}`);
      return { ok: false, dirs: [], errorCode: code };
    }
  }
}
