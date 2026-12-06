import { common, Want, wantConstant } from '@kit.AbilityKit';
import { uniformTypeDescriptor } from '@kit.ArkData';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import { fileUri } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { filePreview } from '@kit.PreviewKit';
import { systemShare } from '@kit.ShareKit';
import { LOG_DOMAIN, LOG_TAG } from '../../common/constants/AppConfig';

/**
 * 文件级系统交互能力：打开、PreviewKit 快速预览、打开所在目录、复制路径、ShareKit 系统分享。
 * 所有关键路径均输出 hilog，方便真机与模拟器排查权限或系统拉起问题。
 */
export class FileActionService {
  /** 调用系统默认应用打开文件，或在文件管理器中打开目录。 */
  static async openFile(context: common.UIAbilityContext, path: string, isFolder: boolean): Promise<boolean> {
    if (isFolder) {
      return FileActionService.openDirectory(context, path);
    }
    try {
      const uri: string = fileUri.getUriFromPath(path);
      const want: Want = {
        action: 'ohos.want.action.viewData',
        uri: uri,
        flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION,
      };
      hilog.info(LOG_DOMAIN, LOG_TAG, `openFile start: uri=${uri}`);
      await context.startAbility(want);
      return true;
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `openFile failed: code=${e.code} msg=${e.message} path=${path}`);
      return false;
    }
  }

  /** 在鸿蒙 PC 文件管理器中打开并定位到指定目录。 */
  static async openDirectory(context: common.UIAbilityContext, dirPath: string): Promise<boolean> {
    const dirUri: string = fileUri.getUriFromPath(dirPath);
    try {
      // 首选文件管理器注册的隐式 DeepLink：filemanager://openDirectory + parameters.fileUri
      const want: Want = {
        action: 'ohos.want.action.viewData',
        uri: 'filemanager://openDirectory',
        parameters: {
          'fileUri': dirUri,
        },
      };
      hilog.info(LOG_DOMAIN, LOG_TAG, `openDirectory start: dirUri=${dirUri}`);
      await context.startAbility(want);
      return true;
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(LOG_DOMAIN, LOG_TAG, `openDirectory implicit failed (${e.code}): ${e.message}, try explicit`);
      try {
        const fallbackWant: Want = {
          bundleName: 'com.huawei.hmos.filemanager',
          abilityName: 'MainAbility',
          parameters: {
            'fileUri': dirUri,
          },
        };
        await context.startAbility(fallbackWant);
        return true;
      } catch (err2) {
        const e2 = err2 as BusinessError;
        hilog.error(LOG_DOMAIN, LOG_TAG, `openDirectory explicit failed: code=${e2.code} msg=${e2.message}`);
        return false;
      }
    }
  }

  /** 调用鸿蒙系统 PreviewKit 快速预览文件（仅非目录）。 */
  static async previewFile(context: common.UIAbilityContext, path: string, title: string): Promise<boolean> {
    try {
      const uri: string = fileUri.getUriFromPath(path);
      const can: boolean = await filePreview.canPreview(context, uri);
      hilog.info(LOG_DOMAIN, LOG_TAG, `previewFile canPreview=${can} title=${title}`);
      if (!can) {
        return false;
      }
      const info: filePreview.PreviewInfo = {
        title: title,
        uri: uri,
        mimeType: '',
      };
      await filePreview.openPreview(context, info);
      hilog.info(LOG_DOMAIN, LOG_TAG, `previewFile opened: ${title}`);
      return true;
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `previewFile failed: code=${e.code} msg=${e.message} path=${path}`);
      return false;
    }
  }

  /** 在文件管理器中打开所在父目录。 */
  static async locateParent(context: common.UIAbilityContext, path: string): Promise<boolean> {
    const idx: number = path.lastIndexOf('/');
    const parent: string = idx > 0 ? path.slice(0, idx) : path;
    hilog.info(LOG_DOMAIN, LOG_TAG, `locateParent: ${parent}`);
    return FileActionService.openFile(context, parent, true);
  }

  /** 复制完整路径到系统剪贴板。 */
  static async copyPath(path: string): Promise<boolean> {
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, path);
      await pasteboard.getSystemPasteboard().setData(data);
      hilog.info(LOG_DOMAIN, LOG_TAG, `copyPath ok: len=${path.length}`);
      return true;
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `copyPath failed: code=${e.code} msg=${e.message}`);
      return false;
    }
  }

  /** 调用鸿蒙系统 ShareKit 分享文件。 */
  static async shareFile(context: common.UIAbilityContext, path: string, title: string): Promise<boolean> {
    try {
      const uri: string = fileUri.getUriFromPath(path);
      const utd: string = FileActionService.resolveUtd(title);
      const sharedData: systemShare.SharedData = new systemShare.SharedData({
        utd: utd,
        uri: uri,
        title: title,
      });
      const controller: systemShare.ShareController = new systemShare.ShareController(sharedData);
      hilog.info(LOG_DOMAIN, LOG_TAG, `shareFile show: utd=${utd} title=${title}`);
      await controller.show(context, {
        selectionMode: systemShare.SelectionMode.SINGLE,
        previewMode: systemShare.SharePreviewMode.DETAIL,
      });
      return true;
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `shareFile failed: code=${e.code} msg=${e.message} path=${path}`);
      return false;
    }
  }

  private static resolveUtd(name: string): string {
    const dot: number = name.lastIndexOf('.');
    if (dot > 0 && dot < name.length - 1) {
      const ext: string = name.slice(dot).toLowerCase();
      try {
        const inferred: string = uniformTypeDescriptor.getUniformDataTypeByFilenameExtension(ext);
        if (inferred && inferred.length > 0) {
          return inferred;
        }
      } catch (_err) {
        // 未知后缀兜底通用文件类型
      }
    }
    return uniformTypeDescriptor.UniformDataType.FILE;
  }
}
