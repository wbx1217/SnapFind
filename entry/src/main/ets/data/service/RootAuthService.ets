import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileShare, fileUri, picker } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from '../../common/constants/AppConfig';
import { AuthorizedRoot } from '../model/AuthorizedRoot';

/** 鸿蒙 PC「个人」目录固定 URI：授权后即可访问个人下的全部子目录（不限于桌面/文档/下载）。 */
export const PERSONAL_ROOT_URI: string = 'file://docs/storage/Users/currentUser/';

/**
 * 目录授权能力：
 * 使用鸿蒙 2in1 专属 `DocumentSelectOptions.authMode = true` + 固定 `defaultFilePathUri`（个人目录），
 * 冷启动直接弹出单次授权确认弹窗，无需用户手动进文件选择器翻找目录；
 * 随后通过 `fileShare.persistPermission` 持久化授权，后续启动静默 `activatePermission`。
 */
export class RootAuthService {
  private context: common.UIAbilityContext;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  private static rwPolicyOf(uri: string): fileShare.PolicyInfo {
    const policy: fileShare.PolicyInfo = {
      uri: uri,
      operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE,
    };
    return policy;
  }

  private static roPolicyOf(uri: string): fileShare.PolicyInfo {
    const policy: fileShare.PolicyInfo = {
      uri: uri,
      operationMode: fileShare.OperationMode.READ_MODE,
    };
    return policy;
  }

  /**
   * 固定授权「个人」目录（`authMode = true` + `file://docs/storage/Users/currentUser/`）：
   * - 末尾斜杠可避免系统报 `forbidden default file path uri` / 「不存在“home”」；
   * - `authMode = true` 由系统锁定只能授权「个人」目录并展示系统提示条，防止用户误选其他目录；
   * - 授权后通过 `fileShare.persistPermission` 持久化，后续启动全程静默激活。
   * 用户取消返回 null。
   */
  async pickRoot(): Promise<AuthorizedRoot | null> {
    try {
      const documentPicker = new picker.DocumentViewPicker(this.context);
      const options = new picker.DocumentSelectOptions();
      options.selectMode = picker.DocumentSelectMode.FOLDER;
      options.defaultFilePathUri = PERSONAL_ROOT_URI;
      options.authMode = true;
      hilog.info(LOG_DOMAIN, LOG_TAG, `pickRoot authMode=true uri=${PERSONAL_ROOT_URI}`);
      const uris: string[] = await documentPicker.select(options);
      hilog.info(LOG_DOMAIN, LOG_TAG, `pickRoot returned count=${uris.length}`);

      if (uris.length === 0) {
        return null;
      }
      const uri: string = uris[0];
      try {
        await fileShare.persistPermission([RootAuthService.rwPolicyOf(uri)]);
      } catch (rwErr) {
        const re = rwErr as BusinessError;
        hilog.warn(LOG_DOMAIN, LOG_TAG, `persist RW failed (code=${re.code}), degrading to RO`);
        await fileShare.persistPermission([RootAuthService.roPolicyOf(uri)]);
      }
      const rawPath: string = new fileUri.FileUri(uri).path;
      const path: string = rawPath.length > 1 ? rawPath.replace(/\/+$/, '') : rawPath;
      const root: AuthorizedRoot = {
        uri: uri,
        path: path,
        label: RootAuthService.labelOf(path),
      };
      hilog.info(LOG_DOMAIN, LOG_TAG, 'root authorized');
      return root;
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `pickRoot failed: code=${e.code} msg=${e.message}`);
      return null;
    }
  }

  /** 冷启动激活已持久化的授权：优先尝试读写双权限，兼容老用户的只读授权。 */
  async activate(uri: string): Promise<boolean> {
    try {
      await fileShare.activatePermission([RootAuthService.rwPolicyOf(uri)]);
      return true;
    } catch (rwErr) {
      const re = rwErr as BusinessError;
      hilog.warn(LOG_DOMAIN, LOG_TAG, `activate RW failed (code=${re.code}), fallback to RO`);
      try {
        await fileShare.activatePermission([RootAuthService.roPolicyOf(uri)]);
        return true;
      } catch (err) {
        const e = err as BusinessError;
        hilog.error(LOG_DOMAIN, LOG_TAG, `activate permission failed: ${e.code}`);
        return false;
      }
    }
  }

  async release(uri: string): Promise<void> {
    try {
      await fileShare.deactivatePermission([RootAuthService.rwPolicyOf(uri)]);
    } catch (rwErr) {
      const re = rwErr as BusinessError;
      hilog.warn(LOG_DOMAIN, LOG_TAG, `deactivate RW failed (code=${re.code}), fallback to RO`);
      try {
        await fileShare.deactivatePermission([RootAuthService.roPolicyOf(uri)]);
      } catch (err) {
        const e = err as BusinessError;
        hilog.error(LOG_DOMAIN, LOG_TAG, `deactivate permission failed: ${e.code}`);
      }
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
