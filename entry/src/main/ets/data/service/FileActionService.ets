import { common, OpenLinkOptions, Want, wantConstant } from '@kit.AbilityKit';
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
  /** 规范化路径：合并多余双斜杠并去掉尾部斜杠，避免文件管理器报「非法特殊字符」。 */
  private static normalizePath(rawPath: string): string {
    const collapsed: string = rawPath.replace(/\/+/g, '/');
    return collapsed.length > 1 ? collapsed.replace(/\/+$/, '') : collapsed;
  }

  /** 根据文件名后缀通过 UTD 解析精确 MIME Type，便于系统路由到 WPS 等默认应用。 */
  private static resolveMimeType(pathOrName: string): string {
    const slash: number = pathOrName.lastIndexOf('/');
    const name: string = slash >= 0 ? pathOrName.slice(slash + 1) : pathOrName;
    const dot: number = name.lastIndexOf('.');
    if (dot <= 0 || dot >= name.length - 1) {
      return '';
    }
    const ext: string = name.slice(dot).toLowerCase();
    try {
      const utd: string = uniformTypeDescriptor.getUniformDataTypeByFilenameExtension(ext);
      if (utd && utd.length > 0) {
        const desc: uniformTypeDescriptor.TypeDescriptor = uniformTypeDescriptor.getTypeDescriptor(utd);
        if (desc && desc.mimeTypes && desc.mimeTypes.length > 0) {
          return desc.mimeTypes[0];
        }
      }
    } catch (_err) {
      // 未知后缀返回空串
    }
    return '';
  }

  /** 调用系统默认应用打开文件（携带精确 MIME Type 路由至 WPS 等已安装应用），或在文件管理器中打开目录。 */
  static async openFile(context: common.UIAbilityContext, path: string, isFolder: boolean): Promise<boolean> {
    const cleanPath: string = FileActionService.normalizePath(path);
    if (isFolder) {
      return FileActionService.openDirectory(context, cleanPath);
    }
    const uri: string = fileUri.getUriFromPath(cleanPath);
    const mimeType: string = FileActionService.resolveMimeType(cleanPath);

    // 优先带精确 MIME Type + 读写权限（WPS 等办公应用优先响应编辑/打开）；
    // 若仅持有只读目录权限导致写标志被拒，自动降级为精确 MIME Type + 只读权限。
    const rwWant: Want = {
      action: 'ohos.want.action.viewData',
      uri: uri,
      flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION | wantConstant.Flags.FLAG_AUTH_WRITE_URI_PERMISSION,
    };
    if (mimeType.length > 0) {
      rwWant.type = mimeType;
    }
    try {
      hilog.info(LOG_DOMAIN, LOG_TAG, `openFile start(rw): type=${mimeType} uri=${uri}`);
      await context.startAbility(rwWant);
      return true;
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(LOG_DOMAIN, LOG_TAG, `openFile(rw) failed (${e.code}): ${e.message}, fallback read-only`);
      try {
        const roWant: Want = {
          action: 'ohos.want.action.viewData',
          uri: uri,
          flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION,
        };
        if (mimeType.length > 0) {
          roWant.type = mimeType;
        }
        hilog.info(LOG_DOMAIN, LOG_TAG, `openFile start(ro): type=${mimeType} uri=${uri}`);
        await context.startAbility(roWant);
        return true;
      } catch (err2) {
        const e2 = err2 as BusinessError;
        hilog.error(LOG_DOMAIN, LOG_TAG, `openFile failed: code=${e2.code} msg=${e2.message} path=${cleanPath}`);
        return false;
      }
    }
  }

  /** 在鸿蒙 PC 文件管理器中打开目录；可选附带 `focusName` 用于定位高亮条目。 */
  static async openDirectory(
    context: common.UIAbilityContext,
    targetPath: string,
    focusName: string = ''
  ): Promise<boolean> {
    const cleanTarget: string = FileActionService.normalizePath(targetPath);
    const targetUri: string = fileUri.getUriFromPath(cleanTarget);
    const params: Record<string, Object> = focusName.length > 0
      ? { 'fileUri': targetUri, 'fileName': focusName }
      : { 'fileUri': targetUri };
    try {
      // 官方推荐 openLink + filemanager://openDirectory + parameters.fileUri
      // 传入文件本身 URI 时，文件管理器会自动停在父目录并调用 jumpToFocusFile 高亮选中该文件。
      const options: OpenLinkOptions = {
        appLinkingOnly: false,
        parameters: params,
      };
      hilog.info(LOG_DOMAIN, LOG_TAG, `openDirectory openLink: uri=${targetUri} focus=${focusName}`);
      await context.openLink('filemanager://openDirectory', options);
      return true;
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(LOG_DOMAIN, LOG_TAG, `openDirectory openLink failed (${e.code}): ${e.message}, try startAbility`);
      try {
        const fallbackWant: Want = {
          bundleName: 'com.huawei.hmos.filemanager',
          abilityName: 'MainAbility',
          parameters: params,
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
      const cleanPath: string = FileActionService.normalizePath(path);
      const uri: string = fileUri.getUriFromPath(cleanPath);
      const can: boolean = await filePreview.canPreview(context, uri);
      hilog.info(LOG_DOMAIN, LOG_TAG, `previewFile canPreview=${can} title=${title}`);
      if (!can) {
        return false;
      }
      const info: filePreview.PreviewInfo = {
        title: title,
        uri: uri,
        mimeType: FileActionService.resolveMimeType(cleanPath),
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

  /**
   * 在文件管理器中打开所在父目录并高亮聚焦所选条目：
   * - 文件：直接传文件本身的 URI 给 `filemanager://openDirectory`，系统会自动打开其父目录并高亮选中该文件；
   * - 文件夹：传父目录 URI + `fileName`（文件夹名）定位高亮该文件夹。
   */
  static async locateParent(
    context: common.UIAbilityContext,
    path: string,
    isFolder: boolean = false
  ): Promise<boolean> {
    const cleanPath: string = FileActionService.normalizePath(path);
    const idx: number = cleanPath.lastIndexOf('/');
    const leaf: string = idx >= 0 ? cleanPath.slice(idx + 1) : cleanPath;
    if (isFolder) {
      const parent: string = idx > 0 ? cleanPath.slice(0, idx) : cleanPath;
      hilog.info(LOG_DOMAIN, LOG_TAG, `locateParent(folder): parent=${parent} focus=${leaf}`);
      return FileActionService.openDirectory(context, parent, leaf);
    }
    hilog.info(LOG_DOMAIN, LOG_TAG, `locateParent(file): target=${cleanPath} focus=${leaf}`);
    return FileActionService.openDirectory(context, cleanPath, leaf);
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
      const cleanPath: string = FileActionService.normalizePath(path);
      const uri: string = fileUri.getUriFromPath(cleanPath);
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
