import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileShare, fileUri, picker } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from '../../common/constants/AppConfig';
import { AuthorizedRoot } from '../model/AuthorizedRoot';

/** 鸿蒙 PC「个人」目录固定 URI：授权后即可访问个人下的全部子目录（不限于桌面/文档/下载）。 */
export const PERSONAL_ROOT_URI: string = 'file://docs/storage/Users/currentUser/';

/** 实际拿到的持久化权限：rw = 可写（移入回收站），ro = 只读回退。 */
export type RootAccessMode = 'rw' | 'ro';

/**
 * 冷启动激活结果：
 * - active：持久化授权仍有效，mode 为实际激活到的权限；
 * - revoked：持久化授权已被用户撤销或 URI 已失效，应清掉本地授权记录；
 * - transient_error：系统 IPC/服务瞬时异常，**不得**清掉本地授权记录，应保留旧范围并提示稍后重试。
 */
export type RootActivationState = 'active' | 'revoked' | 'transient_error';

export interface RootActivation {
  state: RootActivationState;
  mode: RootAccessMode;
  /** 失败时的系统错误码；0 表示无。 */
  code: number;
  /** 可直接展示给用户的中文原因；成功时为空串。 */
  reason: string;
}

/**
 * 可判定为「授权记录已失效/被用户撤销」的错误码：
 * 201 权限校验失败、401 参数/URI 非法、13900001 操作不允许、13900002 URI 不存在、
 * 13900012 权限拒绝、13900020 参数非法。
 * 其余错误（如 13900042 未知错误、13900010 重试、13900011 内存不足、未识别的新码）
 * 一律按瞬时故障保守处理——宁可在下次冷启动重试，也不能一次 IPC 抖动就永久删除用户授权。
 */
const PERMANENT_ACTIVATION_CODES: number[] = [201, 401, 13900001, 13900002, 13900012, 13900020];

function errorCodeOf(err: Object): number {
  const e = err as BusinessError;
  return typeof e.code === 'number' && Number.isFinite(e.code) ? e.code : -1;
}

/**
 * 目录授权能力：
 * 使用鸿蒙 2in1 专属 `DocumentSelectOptions.authMode = true` + 固定 `defaultFilePathUri`（个人目录），
 * 冷启动直接弹出单次授权确认弹窗，无需用户手动进文件选择器翻找目录；
 * 随后通过 `fileShare.persistPermission` 持久化授权，后续启动静默 `activatePermission`。
 *
 * 写权限策略（P2-33）：优先持久化 RW；RW persist 失败才回退 RO，并如实记录 `grantedMode`。
 * 上层（ScanRootManager / 删除动作 UI）必须读取 `getGrantedMode()`，只有真正 RW 才能提示
 * 「写入权限已更新」，只读回退时停止反复假装成功。
 */
export class RootAuthService {
  private context: common.UIAbilityContext;
  private grantedMode: RootAccessMode = 'ro';

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  /** 最近一次 Picker 授权或冷启动激活实际拿到的权限模式（默认只读）。 */
  getGrantedMode(): RootAccessMode {
    return this.grantedMode;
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

  private static isPermanentActivationCode(code: number): boolean {
    return PERMANENT_ACTIVATION_CODES.indexOf(code) >= 0;
  }

  /**
   * 固定授权「个人」目录（`authMode = true` + `file://docs/storage/Users/currentUser/`）：
   * - 末尾斜杠可避免系统报 `forbidden default file path uri` / 「不存在“home”」；
   * - `authMode = true` 由系统锁定只能授权「个人」目录并展示系统提示条，防止用户误选其他目录；
   * - 授权后通过 `fileShare.persistPermission` 持久化，后续启动全程静默激活。
   * - 持久化 RW 失败会回落 RO，并通过 `getGrantedMode()` 如实暴露，避免虚报可写。
   * 用户取消返回 null。
   */
  async pickRoot(): Promise<AuthorizedRoot | null> {
    this.grantedMode = 'ro';
    try {
      const documentPicker = new picker.DocumentViewPicker(this.context);
      const options = new picker.DocumentSelectOptions();
      options.selectMode = picker.DocumentSelectMode.FOLDER;
      options.defaultFilePathUri = PERSONAL_ROOT_URI;
      options.authMode = true;
      // 只记模式，不把任何 URI/路径写进日志（P2-34）。
      hilog.info(LOG_DOMAIN, LOG_TAG, 'pickRoot authMode=true fixed personal root');
      const uris: string[] = await documentPicker.select(options);
      hilog.info(LOG_DOMAIN, LOG_TAG, `pickRoot returned count=${uris.length}`);

      if (uris.length === 0) {
        return null;
      }
      const uri: string = uris[0];
      let mode: RootAccessMode = 'rw';
      try {
        await fileShare.persistPermission([RootAuthService.rwPolicyOf(uri)]);
      } catch (rwErr) {
        hilog.warn(LOG_DOMAIN, LOG_TAG,
          `persist RW failed (code=${errorCodeOf(rwErr as Object)}), degrading to RO`);
        try {
          await fileShare.persistPermission([RootAuthService.roPolicyOf(uri)]);
        } catch (roErr) {
          hilog.error(LOG_DOMAIN, LOG_TAG,
            `persist RO also failed (code=${errorCodeOf(roErr as Object)})`);
          return null;
        }
        mode = 'ro';
      }
      this.grantedMode = mode;
      const rawPath: string = new fileUri.FileUri(uri).path;
      const path: string = rawPath.length > 1 ? rawPath.replace(/\/+$/, '') : rawPath;
      const root: AuthorizedRoot = {
        uri: uri,
        path: path,
        label: RootAuthService.labelOf(path),
      };
      hilog.info(LOG_DOMAIN, LOG_TAG, `root authorized mode=${mode}`);
      return root;
    } catch (err) {
      hilog.error(LOG_DOMAIN, LOG_TAG, `pickRoot failed: code=${errorCodeOf(err as Object)}`);
      return null;
    }
  }

  /**
   * 冷启动激活已持久化的授权：优先尝试读写双权限，兼容老用户的只读授权。
   * 返回详细结果，让调用方能区分「授权被撤销/URI 失效」与「一次 IPC 瞬时失败」：
   * 后者绝不能 `authStore.clear()` 把用户授权永久清掉。
   */
  async activate(uri: string): Promise<RootActivation> {
    this.grantedMode = 'ro';
    let rwCode: number = 0;
    try {
      await fileShare.activatePermission([RootAuthService.rwPolicyOf(uri)]);
      this.grantedMode = 'rw';
      return { state: 'active', mode: 'rw', code: 0, reason: '' };
    } catch (rwErr) {
      rwCode = errorCodeOf(rwErr as Object);
      hilog.warn(LOG_DOMAIN, LOG_TAG, `activate RW failed (code=${rwCode}), fallback to RO`);
    }
    let roCode: number = 0;
    try {
      await fileShare.activatePermission([RootAuthService.roPolicyOf(uri)]);
      this.grantedMode = 'ro';
      return { state: 'active', mode: 'ro', code: 0, reason: '' };
    } catch (roErr) {
      roCode = errorCodeOf(roErr as Object);
      hilog.error(LOG_DOMAIN, LOG_TAG,
        `activate permission failed: rw=${rwCode} ro=${roCode}`);
    }
    // RW 的 201 只代表「没有写授权」（老用户只读授权很常见），不能据此判定整条授权失效；
    // 其余永久码才说明 URI 不存在/参数非法/权限被拒。
    const rwSaysInvalid: boolean = rwCode !== 201 && RootAuthService.isPermanentActivationCode(rwCode);
    const finalCode: number = roCode !== 0 ? roCode : rwCode;
    if (RootAuthService.isPermanentActivationCode(roCode) || rwSaysInvalid) {
      return {
        state: 'revoked',
        mode: 'ro',
        code: finalCode,
        reason: '目录授权已失效或被撤销，请重新授权个人目录。',
      };
    }
    return {
      state: 'transient_error',
      mode: 'ro',
      code: finalCode,
      reason: '暂时无法确认目录授权（系统服务繁忙），已保留原有授权范围，请稍后重试。',
    };
  }

  /**
   * 撤销持久化授权（UI 入口见 ScanRootManager.revoke / DirectoryScopeSheet）。
   *
   * 关键区别（P2-33 复审 P1）：
   * - `revokePermission` 才是「删除系统持久化授权记录」；只调用 `deactivatePermission` 仅停用当前会话，
   *   URI 仍留在系统持久化列表里，下次冷启动 `activatePermission` 还能恢复 → 应用内撤销后授权残留。
   *   因此 RW 与 RO 两条策略都必须调用 `revokePermission`，且不能撤销 RW 后就提前返回。
   * - `deactivatePermission` 仅作为 best-effort，停用两条策略的当前会话激活状态，失败不阻塞撤销判定。
   * - 返回 true 仅当两条持久化授权都「已确认撤销或确定不存在」：
   *   优先用 `checkPersistentPermission` 查询真实持久化状态（两者均为 false 才算成功）；
   *   查询不可用/失败时，只有两条 `revokePermission` 都成功才返回 true；
   *   任一仍存在、或撤销/查询出现瞬时/不确定失败 → 返回 false，由上层保留本地授权记录并提示重试。
   */
  async release(uri: string): Promise<boolean> {
    const rwPolicy: fileShare.PolicyInfo = RootAuthService.rwPolicyOf(uri);
    const roPolicy: fileShare.PolicyInfo = RootAuthService.roPolicyOf(uri);
    // 1) 撤销两条持久化授权（RW 失败也要继续处理 RO，绝不提前返回）。
    const rwRevoked: boolean = await RootAuthService.tryRevokePolicy(rwPolicy, 'RW');
    const roRevoked: boolean = await RootAuthService.tryRevokePolicy(roPolicy, 'RO');
    // 2) best-effort 停用两条策略的当前激活状态（不参与最终成功判定）。
    await RootAuthService.tryDeactivatePolicy(rwPolicy, 'RW');
    await RootAuthService.tryDeactivatePolicy(roPolicy, 'RO');
    // 3) 查询系统持久化状态做最终确认。
    const persisted: boolean[] | null = await RootAuthService.queryPersisted(uri);
    if (persisted !== null && persisted.length >= 2) {
      const rwStillPersisted: boolean = persisted[0] === true;
      const roStillPersisted: boolean = persisted[1] === true;
      if (!rwStillPersisted && !roStillPersisted) {
        this.grantedMode = 'ro';
        return true;
      }
      hilog.warn(LOG_DOMAIN, LOG_TAG,
        `revoke: persisted grant still present (rw=${rwStillPersisted} ro=${roStillPersisted})`);
      return false;
    }
    // 查询 API 不可用/失败：只能以两条 revokePermission 是否都成功作为保守判据。
    if (!rwRevoked || !roRevoked) {
      hilog.warn(LOG_DOMAIN, LOG_TAG,
        `revoke: unverifiable and incomplete (rwRevoked=${rwRevoked} roRevoked=${roRevoked})`);
      return false;
    }
    this.grantedMode = 'ro';
    return true;
  }

  /** 撤销某一策略的持久化授权；失败只记错误码，返回是否成功（不抛出）。 */
  private static async tryRevokePolicy(policy: fileShare.PolicyInfo, label: string): Promise<boolean> {
    try {
      await fileShare.revokePermission([policy]);
      return true;
    } catch (err) {
      hilog.warn(LOG_DOMAIN, LOG_TAG,
        `revokePermission ${label} failed (code=${errorCodeOf(err as Object)})`);
      return false;
    }
  }

  /** 停用某一策略的当前会话激活；失败只记错误码（best-effort，不抛出）。 */
  private static async tryDeactivatePolicy(policy: fileShare.PolicyInfo, label: string): Promise<void> {
    try {
      await fileShare.deactivatePermission([policy]);
    } catch (err) {
      hilog.warn(LOG_DOMAIN, LOG_TAG,
        `deactivatePermission ${label} failed (code=${errorCodeOf(err as Object)})`);
    }
  }

  /**
   * 查询 RW/RO 两条策略的系统持久化状态。
   * 返回 null 表示无法确认（API 不可用 / 查询失败），调用方需退回保守判据。
   */
  private static async queryPersisted(uri: string): Promise<boolean[] | null> {
    try {
      const states: boolean[] = await fileShare.checkPersistentPermission([
        RootAuthService.rwPolicyOf(uri), RootAuthService.roPolicyOf(uri),
      ]);
      return Array.isArray(states) ? states : null;
    } catch (err) {
      hilog.warn(LOG_DOMAIN, LOG_TAG,
        `checkPersistentPermission unavailable (code=${errorCodeOf(err as Object)})`);
      return null;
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
