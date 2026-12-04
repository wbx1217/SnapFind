import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileShare, fileUri, picker } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from '../../common/constants/AppConfig';
import { AuthorizedRoot } from '../model/AuthorizedRoot';

/**
 * 目录授权能力：Picker 选目录 → 持久化授权 → URI 转沙箱路径。
 * 只负责授权本身，不关心要索引哪些子目录。
 */
export class RootAuthService {
  private context: common.UIAbilityContext;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  private static policyOf(uri: string): fileShare.PolicyInfo {
    const policy: fileShare.PolicyInfo = {
      uri: uri,
      operationMode: fileShare.OperationMode.READ_MODE,
    };
    return policy;
  }

  /** 用户取消返回 null；授权失败抛异常由上层决定是否提示。 */
  async pickRoot(): Promise<AuthorizedRoot | null> {
    const documentPicker = new picker.DocumentViewPicker(this.context);
    const options = new picker.DocumentSelectOptions();
    options.selectMode = picker.DocumentSelectMode.FOLDER;
    const uris: string[] = await documentPicker.select(options);
    if (uris.length === 0) {
      return null;
    }
    const uri: string = uris[0];
    await fileShare.persistPermission([RootAuthService.policyOf(uri)]);
    const path: string = new fileUri.FileUri(uri).path;
    const root: AuthorizedRoot = {
      uri: uri,
      path: path,
      label: RootAuthService.labelOf(path),
    };
    hilog.info(LOG_DOMAIN, LOG_TAG, `root authorized: ${path}`);
    return root;
  }

  /** 冷启动激活已持久化的授权；失败不致命，读不到目录时上层会提示重新授权。 */
  async activate(uri: string): Promise<boolean> {
    try {
      await fileShare.activatePermission([RootAuthService.policyOf(uri)]);
      return true;
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `activate permission failed: ${e.code}`);
      return false;
    }
  }

  async release(uri: string): Promise<void> {
    try {
      await fileShare.deactivatePermission([RootAuthService.policyOf(uri)]);
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `deactivate permission failed: ${e.code}`);
    }
  }

  private static labelOf(path: string): string {
    const segments: string[] = path.split('/');
    for (let i = segments.length - 1; i >= 0; i--) {
      const segment: string = segments[i];
      if (segment.length === 0) {
        continue;
      }
      return segment === 'currentUser' ? '个人' : segment;
    }
    return path;
  }
}
