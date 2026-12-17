import { common, OpenLinkOptions, Want, wantConstant } from '@kit.AbilityKit';
import { unifiedDataChannel, uniformDataStruct, uniformTypeDescriptor } from '@kit.ArkData';
import { window } from '@kit.ArkUI';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import { fileIo, fileUri } from '@kit.CoreFileKit';
import { fileManagerService } from '@kit.FileManagerServiceKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { filePreview } from '@kit.PreviewKit';
import { harmonyShare, systemShare } from '@kit.ShareKit';
import { LOG_DOMAIN, LOG_TAG } from '../../common/constants/AppConfig';
import { SearchEngineBridge } from '../native/SearchEngineBridge';

export type TrashResult = 'ok' | 'not_found' | 'no_permission' | 'unsupported' | 'failed';

export interface CopyFileTarget {
  path: string;
  isFolder: boolean;
  failed: boolean;
}

/**
 * 文件级系统交互能力：打开、PreviewKit 快速预览、打开所在目录、复制路径、ShareKit 系统分享。
 * 所有关键路径均输出 hilog，方便真机与模拟器排查权限或系统拉起问题。
 */
export class FileActionService {
  private static safeRecordVisit(path: string, isDir: boolean): void {
    try {
      SearchEngineBridge.recordVisit(path, isDir);
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(LOG_DOMAIN, LOG_TAG, `recordVisit ignored: code=${e.code}`);
    }
  }

  /** 规范化路径：合并多余双斜杠并去掉尾部斜杠，避免文件管理器报「非法特殊字符」。 */
  private static normalizePath(rawPath: string): string {
    const collapsed: string = rawPath.replace(/\/+/g, '/');
    return collapsed.length > 1 ? collapsed.replace(/\/+$/, '') : collapsed;
  }

  /** 判断本地文件或目录是否仍存在，用于区分「已删除/移动」与「无打开方式/不支持预览」。 */
  static fileExists(path: string): boolean {
    const cleanPath: string = FileActionService.normalizePath(path);
    if (cleanPath.length === 0) {
      return false;
    }
    try {
      return fileIo.accessSync(cleanPath);
    } catch (_err) {
      return false;
    }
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

  /** 调用系统默认应用打开文件（携带精确 MIME Type 路由至已安装应用），或在文件管理器中打开目录。 */
  static async openFile(context: common.UIAbilityContext, path: string, isFolder: boolean): Promise<boolean> {
    const cleanPath: string = FileActionService.normalizePath(path);
    if (isFolder) {
      return FileActionService.openDirectory(context, cleanPath);
    }
    const mimeType: string = FileActionService.resolveMimeType(cleanPath);
    let uri: string = '';
    try {
      uri = fileUri.getUriFromPath(cleanPath);
      // 关键：本应用通过 Picker 持久化持有的是 READ_MODE，因此跨应用临时授权 flags 必须严格使用
      // FLAG_AUTH_READ_URI_PERMISSION（若附加 WRITE 标志，UPMS 会因调用方无写权限而整条拒绝授权，
      // 导致目标应用拉起后读不到文件、停在主页或提示「该文件可能已移动或重命名」）。
      const want: Want = {
        action: 'ohos.want.action.viewData',
        uri: uri,
        flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION,
      };
      if (mimeType.length > 0) {
        want.type = mimeType;
      }
      hilog.info(LOG_DOMAIN, LOG_TAG, `openFile start: type=${mimeType}`);
      await context.startAbility(want);
      FileActionService.safeRecordVisit(cleanPath, false);
      return true;
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(LOG_DOMAIN, LOG_TAG, `openFile with type failed (${e.code}), retry without type`);
      if (mimeType.length === 0 || uri.length === 0) {
        return false;
      }
      try {
        const fallbackWant: Want = {
          action: 'ohos.want.action.viewData',
          uri: uri,
          flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION,
        };
        await context.startAbility(fallbackWant);
        FileActionService.safeRecordVisit(cleanPath, false);
        return true;
      } catch (err2) {
        const e2 = err2 as BusinessError;
        hilog.error(LOG_DOMAIN, LOG_TAG, `openFile failed: code=${e2.code}`);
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
    let params: Record<string, Object> = {};
    try {
      const targetUri: string = fileUri.getUriFromPath(cleanTarget);
      params = focusName.length > 0
        ? { 'fileUri': targetUri, 'fileName': focusName }
        : { 'fileUri': targetUri };
      // 官方推荐 openLink + filemanager://openDirectory + parameters.fileUri
      // 传入文件本身 URI 时，文件管理器会自动停在父目录并调用 jumpToFocusFile 高亮选中该文件。
      const options: OpenLinkOptions = {
        appLinkingOnly: false,
        parameters: params,
      };
      hilog.info(LOG_DOMAIN, LOG_TAG, `openDirectory openLink (hasFocus=${focusName.length > 0})`);
      await context.openLink('filemanager://openDirectory', options);
      if (focusName.length === 0) {
        FileActionService.safeRecordVisit(cleanTarget, true);
      }
      return true;
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(LOG_DOMAIN, LOG_TAG, `openDirectory openLink failed (${e.code}), try startAbility`);
      if (Object.keys(params).length === 0) {
        return false;
      }
      try {
        const fallbackWant: Want = {
          bundleName: 'com.huawei.hmos.filemanager',
          abilityName: 'MainAbility',
          parameters: params,
        };
        await context.startAbility(fallbackWant);
        if (focusName.length === 0) {
          FileActionService.safeRecordVisit(cleanTarget, true);
        }
        return true;
      } catch (err2) {
        const e2 = err2 as BusinessError;
        hilog.error(LOG_DOMAIN, LOG_TAG, `openDirectory explicit failed: code=${e2.code}`);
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
      hilog.info(LOG_DOMAIN, LOG_TAG, `previewFile canPreview=${can}`);
      if (!can) {
        return false;
      }
      const info: filePreview.PreviewInfo = {
        title: title,
        uri: uri,
        mimeType: FileActionService.resolveMimeType(cleanPath),
      };
      await filePreview.openPreview(context, info);
      hilog.info(LOG_DOMAIN, LOG_TAG, 'previewFile opened');
      FileActionService.safeRecordVisit(cleanPath, false);
      return true;
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `previewFile failed: code=${e.code}`);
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
    FileActionService.safeRecordVisit(cleanPath, isFolder);
    const idx: number = cleanPath.lastIndexOf('/');
    const leaf: string = idx >= 0 ? cleanPath.slice(idx + 1) : cleanPath;
    if (isFolder) {
      const parent: string = idx > 0 ? cleanPath.slice(0, idx) : cleanPath;
      return FileActionService.openDirectory(context, parent, leaf);
    }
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

  /** 根据文件名后缀解析标准 UTD 类型（供 UDMF FileUri 跨应用拖拽与剪贴板使用）。 */
  private static resolveFileUtd(pathOrName: string, isFolder: boolean): string {
    if (isFolder) {
      return uniformTypeDescriptor.UniformDataType.FOLDER;
    }
    const slash: number = pathOrName.lastIndexOf('/');
    const name: string = slash >= 0 ? pathOrName.slice(slash + 1) : pathOrName;
    const dot: number = name.lastIndexOf('.');
    if (dot > 0 && dot < name.length - 1) {
      const ext: string = name.slice(dot).toLowerCase();
      try {
        const utd: string = uniformTypeDescriptor.getUniformDataTypeByFilenameExtension(ext);
        if (utd && utd.length > 0) {
          return utd;
        }
      } catch (_err) {
        // 未知后缀回退 general.file
      }
    }
    return uniformTypeDescriptor.UniformDataType.FILE;
  }

  private static buildFileUriRecord(path: string, isFolder: boolean): unifiedDataChannel.UnifiedRecord | null {
    const cleanPath: string = FileActionService.normalizePath(path);
    if (cleanPath.length === 0) {
      return null;
    }
    const uri: string = fileUri.getUriFromPath(cleanPath);
    const slash: number = cleanPath.lastIndexOf('/');
    const leaf: string = slash >= 0 ? cleanPath.slice(slash + 1) : cleanPath;
    const fileType: string = FileActionService.resolveFileUtd(cleanPath, isFolder);

    const fileUriStruct: uniformDataStruct.FileUri = {
      uniformDataType: 'general.file-uri',
      oriUri: uri,
      fileType: fileType,
      details: {
        'name': leaf,
      },
    };
    return new unifiedDataChannel.UnifiedRecord(
      uniformTypeDescriptor.UniformDataType.FILE_URI,
      fileUriStruct
    );
  }

  /**
   * 构造可供鸿蒙 2in1 桌面、文件管理器与第三方应用识别的 UDMF FileUri 数据：
   * 使用标准 `uniformDataStruct.FileUri` (`general.file-uri` + 精确 `fileType` UTD + `CROSS_APP`)，
   * 解决旧 `unifiedDataChannel.File` 拖到桌面无法触发复制的问题。
   */
  static buildFileUnifiedData(path: string, isFolder: boolean): unifiedDataChannel.UnifiedData | null {
    try {
      const record: unifiedDataChannel.UnifiedRecord | null = FileActionService.buildFileUriRecord(path, isFolder);
      if (record === null) {
        return null;
      }
      const data: unifiedDataChannel.UnifiedData = new unifiedDataChannel.UnifiedData(record);
      try {
        data.properties.shareOptions = unifiedDataChannel.ShareOptions.CROSS_APP;
        data.properties.uriAuthorizationPolicies = [unifiedDataChannel.UriPermission.READ];
      } catch (_propErr) {
        // 低版本设备忽略可选属性
      }
      return data;
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `buildFileUnifiedData failed: code=${e.code} msg=${e.message}`);
      return null;
    }
  }

  /** 批量复制多个文件/目录到系统剪贴板（一次写入多条 FileUri，可在桌面或文件管理器直接 Ctrl+V 粘贴）。 */
  static async copyFilesWithMessage(targets: CopyFileTarget[]): Promise<string> {
    if (targets.length === 0) {
      return '未选中任何项目';
    }
    if (targets.length === 1) {
      return FileActionService.copyFileWithMessage(targets[0].path, targets[0].isFolder, targets[0].failed);
    }
    try {
      let data: unifiedDataChannel.UnifiedData | null = null;
      let addedCount: number = 0;
      for (const t of targets) {
        if (t.failed || !FileActionService.fileExists(t.path)) {
          continue;
        }
        const record: unifiedDataChannel.UnifiedRecord | null =
          FileActionService.buildFileUriRecord(t.path, t.isFolder);
        if (record === null) {
          continue;
        }
        if (data === null) {
          data = new unifiedDataChannel.UnifiedData(record);
        } else {
          data.addRecord(record);
        }
        addedCount += 1;
      }
      if (data === null || addedCount === 0) {
        return '所选项目均不存在，可能已被移动或删除';
      }
      try {
        data.properties.shareOptions = unifiedDataChannel.ShareOptions.CROSS_APP;
        data.properties.uriAuthorizationPolicies = [unifiedDataChannel.UriPermission.READ];
      } catch (_propErr) {
        // ignore
      }
      await pasteboard.getSystemPasteboard().setUnifiedData(data);
      hilog.info(LOG_DOMAIN, LOG_TAG, `copyFiles ok: count=${addedCount}/${targets.length}`);
      return addedCount === targets.length
        ? `已复制 ${addedCount} 项`
        : `已复制 ${addedCount} 项，${targets.length - addedCount} 项不存在`;
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `copyFiles failed: code=${e.code} msg=${e.message}`);
      return '批量复制失败';
    }
  }

  /** 复制真实文件或目录到系统剪贴板，返回面向用户的中文提示文案（统一错误边界与文案）。 */
  static async copyFileWithMessage(path: string, isFolder: boolean, failed: boolean = false): Promise<string> {
    if (failed || !FileActionService.fileExists(path)) {
      return isFolder ? '文件夹不存在，可能已被移动或删除' : '文件不存在，可能已被移动或删除';
    }
    const ok: boolean = await FileActionService.copyFile(path, isFolder);
    return ok ? '已复制' : '复制失败';
  }

  /** 复制真实文件或目录到系统剪贴板，支持在桌面/文件管理器/第三方应用中 Ctrl+V 直接粘贴。 */
  static async copyFile(path: string, isFolder: boolean): Promise<boolean> {
    if (!FileActionService.fileExists(path)) {
      return false;
    }
    try {
      const data: unifiedDataChannel.UnifiedData | null = FileActionService.buildFileUnifiedData(path, isFolder);
      if (data === null) {
        return false;
      }
      await pasteboard.getSystemPasteboard().setUnifiedData(data);
      FileActionService.safeRecordVisit(FileActionService.normalizePath(path), isFolder);
      hilog.info(LOG_DOMAIN, LOG_TAG, `copyFile ok: isFolder=${isFolder}`);
      return true;
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `copyFile failed: code=${e.code} msg=${e.message}`);
      return false;
    }
  }

  /** 调用鸿蒙 FileManagerServiceKit 将文件或目录移至系统回收站（非彻底删除）。 */
  static async moveToTrash(path: string): Promise<TrashResult> {
    const cleanPath: string = FileActionService.normalizePath(path);
    if (!canIUse('SystemCapability.FileManagement.FileManagerService.Core')) {
      return 'unsupported';
    }
    if (!FileActionService.fileExists(cleanPath)) {
      return 'not_found';
    }
    try {
      const uri: string = fileUri.getUriFromPath(cleanPath);
      await fileManagerService.deleteToTrash(uri);
      hilog.info(LOG_DOMAIN, LOG_TAG, 'moveToTrash ok');
      return 'ok';
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `moveToTrash failed: code=${e.code} msg=${e.message}`);
      if (e.code === 1014000001 || e.code === 13900012 || e.code === 201) {
        return 'no_permission';
      }
      if (e.code === 1014000002 || e.code === 13900002) {
        return 'not_found';
      }
      return 'failed';
    }
  }

  /** 当前与分享面板绑定的碰一碰清理闭包（面板关闭或页面销毁时自动解绑，零常驻开销）。 */
  private static knockCleanup: (() => void) | null = null;
  /** 递增会话号：避免 clearActiveKnockShare() 或并发 shareFile() 在 await 期间被旧回调反注册。 */
  private static knockSessionId: number = 0;
  /** 分享拉起中的重入锁：防止连点「分享」导致第二次 show() 失败并误清第一次的碰一碰会话。 */
  private static shareInFlight: boolean = false;

  /** 解绑当前处于激活态的碰一碰分享监听。 */
  static clearActiveKnockShare(): void {
    FileActionService.knockSessionId++;
    if (FileActionService.knockCleanup !== null) {
      const cleanup: () => void = FileActionService.knockCleanup;
      FileActionService.knockCleanup = null;
      try {
        cleanup();
      } catch (_err) {
        // ignore
      }
    }
  }

  /**
   * 仅在分享面板打开期间激活当前文件的碰一碰分享（harmonyShare.on('knockShare')）：
   * - 2in1 多窗设备优先携带主窗口 windowId + sendOnly=true；
   * - 分享面板 dismiss 或异常时自动注销，平时不常驻任何传感器/通信监听。
   */
  private static async activateKnockShare(
    context: common.UIAbilityContext,
    sharedData: systemShare.SharedData
  ): Promise<void> {
    FileActionService.clearActiveKnockShare();
    const session: number = FileActionService.knockSessionId;
    if (!canIUse('SystemCapability.Collaboration.HarmonyShare')) {
      return;
    }
    const callback = (target: harmonyShare.SharableTarget): void => {
      try {
        target.share(sharedData);
        hilog.info(LOG_DOMAIN, LOG_TAG, 'knockShare triggered for active share sheet');
      } catch (err) {
        const e = err as BusinessError;
        hilog.error(LOG_DOMAIN, LOG_TAG, `knockShare target.share failed: ${e.code} ${e.message}`);
      }
    };

    try {
      let windowId: number = -1;
      try {
        const win: window.Window = await window.getLastWindow(context);
        windowId = win.getWindowProperties().id;
      } catch (_winErr) {
        windowId = -1;
      }
      // await 期间若已触发清理或开启了新的分享会话，放弃注册，防止监听泄漏。
      if (session !== FileActionService.knockSessionId) {
        return;
      }
      if (windowId >= 0) {
        const capability: harmonyShare.SendCapabilityRegistry = {
          windowId: windowId,
          sendOnly: true,
        };
        harmonyShare.on('knockShare', capability, callback);
        FileActionService.knockCleanup = (): void => {
          harmonyShare.off('knockShare', capability, callback);
          hilog.info(LOG_DOMAIN, LOG_TAG, `knockShare deactivated (windowId=${windowId})`);
        };
        hilog.info(LOG_DOMAIN, LOG_TAG, `knockShare activated (windowId=${windowId})`);
      } else {
        harmonyShare.on('knockShare', callback);
        FileActionService.knockCleanup = (): void => {
          harmonyShare.off('knockShare', callback);
          hilog.info(LOG_DOMAIN, LOG_TAG, 'knockShare deactivated');
        };
        hilog.info(LOG_DOMAIN, LOG_TAG, 'knockShare activated');
      }
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(LOG_DOMAIN, LOG_TAG, `activateKnockShare skipped: ${e.code} ${e.message}`);
    }
  }

  /** 调用鸿蒙系统 ShareKit 分享文件，并与面板生命周期同步启停碰一碰分享。 */
  static async shareFile(context: common.UIAbilityContext, path: string, title: string): Promise<boolean> {
    if (FileActionService.shareInFlight) {
      return true;
    }
    FileActionService.shareInFlight = true;
    let controller: systemShare.ShareController | null = null;
    let onDismiss: (() => void) | null = null;
    try {
      const cleanPath: string = FileActionService.normalizePath(path);
      const uri: string = fileUri.getUriFromPath(cleanPath);
      const utd: string = FileActionService.resolveUtd(title);
      const sharedData: systemShare.SharedData = new systemShare.SharedData({
        utd: utd,
        uri: uri,
        title: title,
      });
      const ctrl: systemShare.ShareController = new systemShare.ShareController(sharedData);
      controller = ctrl;
      const dismissHandler = (): void => {
        try {
          ctrl.off('dismiss', dismissHandler);
        } catch (_err) {
          // ignore
        }
        FileActionService.clearActiveKnockShare();
      };
      onDismiss = dismissHandler;
      ctrl.on('dismiss', dismissHandler);
      await FileActionService.activateKnockShare(context, sharedData);

      hilog.info(LOG_DOMAIN, LOG_TAG, `shareFile show: utd=${utd}`);
      await ctrl.show(context, {
        selectionMode: systemShare.SelectionMode.SINGLE,
        previewMode: systemShare.SharePreviewMode.DETAIL,
      });
      return true;
    } catch (err) {
      if (controller !== null && onDismiss !== null) {
        try {
          controller.off('dismiss', onDismiss);
        } catch (_offErr) {
          // ignore
        }
      }
      FileActionService.clearActiveKnockShare();
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `shareFile failed: code=${e.code}`);
      return false;
    } finally {
      FileActionService.shareInFlight = false;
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
