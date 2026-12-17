import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from '../../common/constants/AppConfig';
import { ExcludePolicy } from '../../domain/ExcludePolicy';
import { migrateRootInclude, RootExpansionResult } from '../../domain/RootExpansion';
import { ScanConfig } from '../../domain/ScanConfig';
import { SelectionModel } from '../../domain/SelectionModel';
import { AuthorizedRoot } from '../model/AuthorizedRoot';
import { RootAuthStore } from '../repository/RootAuthStore';
import { ScanRootRepository } from '../repository/ScanRootRepository';
import { SelectionSnapshot, SelectionStore } from '../repository/SelectionStore';
import { RootAccessMode, RootActivation, RootAuthService } from './RootAuthService';

/**
 * 目录范围编排服务（原 `domain/ScanRootManager`，因依赖 `@kit.*` 与 data 层而迁入 data/service）：
 * 把「授权根」「勾选结果」「排除名单」组合成引擎需要的扫描参数。
 * 授权来自 Picker 持久化，范围来自目录树勾选，排除名单来自默认开关 + 自定义项。
 *
 * 纯逻辑（三态归一化、根展开迁移、排除名单合成/校验）全部留在 domain 层，
 * 这里只做 IO 编排与状态拼装。
 */
export class ScanRootManager {
  private readonly authStore: RootAuthStore;
  private readonly selectionStore: SelectionStore;
  private readonly authService: RootAuthService;
  private readonly rootRepository: ScanRootRepository = new ScanRootRepository();
  private readonly selection: SelectionModel = new SelectionModel();
  private authorized: AuthorizedRoot | null = null;
  private customExcludeNames: string[] = [];
  private disabledDefaults: string[] = [];
  /** 最近一次实际拿到的权限模式；只有 'rw' 才允许提示写权限已就绪。 */
  private accessMode: RootAccessMode = 'ro';
  private activationState: string = '';
  private activationNotice: string = '';

  constructor(context: common.UIAbilityContext) {
    this.authStore = new RootAuthStore(context);
    this.selectionStore = new SelectionStore(context);
    this.authService = new RootAuthService(context);
  }

  /**
   * 冷启动：
   * 1. 已有持久化授权 → 静默 `activatePermission`，零弹窗直接进入搜索；
   * 2. 授权已被撤销/URI 失效（永久错误）→ 清除失效记录，展示「立即授权」引导；
   * 3. 瞬时 IPC 错误 → **保留**持久化授权与当前范围，记录提示供 UI 展示，下次启动重试；
   * 4. 无授权 → 不在冷启动阶段强拉系统 `DocumentViewPicker`，由用户主动点击后再拉起。
   */
  async initialize(): Promise<void> {
    this.authorized = await this.authStore.load();
    this.accessMode = 'ro';
    this.activationState = '';
    this.activationNotice = '';
    if (this.authorized !== null) {
      const activation: RootActivation = await this.authService.activate(this.authorized.uri);
      if (activation.state === 'active') {
        this.accessMode = activation.mode;
        this.activationState = 'active';
      } else if (activation.state === 'revoked') {
        hilog.warn(LOG_DOMAIN, LOG_TAG,
          `persisted root permission revoked or invalid (code=${activation.code}), clearing stale auth record`);
        this.authorized = null;
        this.accessMode = 'ro';
        this.activationState = 'revoked';
        const staleCleared: boolean = await this.authStore.clear();
        if (!staleCleared) {
          hilog.warn(LOG_DOMAIN, LOG_TAG, 'stale auth record clear failed; will be retried on next launch');
        }
      } else {
        // 瞬时错误：绝不清 authStore；保留旧授权与范围，如实报告，等下次激活重试。
        this.accessMode = 'ro';
        this.activationState = 'transient_error';
        this.activationNotice = activation.reason;
        hilog.warn(LOG_DOMAIN, LOG_TAG,
          `activate permission transient failure (code=${activation.code}), keep persisted auth`);
      }
    }
    await this.reloadSelection();
  }

  /** 目录页保存后重新加载勾选结果与名单开关。 */
  async reloadSelection(): Promise<void> {
    const snapshot: SelectionSnapshot = await this.selectionStore.load();
    if (this.authorized === null) {
      this.customExcludeNames = [];
      this.disabledDefaults = snapshot.disabledDefaults;
      this.selection.load([], []);
      return;
    }
    const root: string = this.authorized.path;
    this.disabledDefaults = snapshot.disabledDefaults;
    // 历史偏好可能带进超长/命中授权根上级段（如 Users）的排除名：先清理，避免冷启动整棵索引被误排除。
    this.customExcludeNames = ExcludePolicy.sanitizeCustomNames(
      snapshot.customExcludeNames, root, this.disabledDefaults);
    // 只认「用户是否提交过」，不认数组是否为空：空选择是合法结果（清空范围），
    // 若按长度判断会被误当成首次使用而回落成默认三目录。
    if (snapshot.saved) {
      // 根不再作为可选项：旧数据里的 includes=[根] 在这里成对迁移成默认子目录 + 保留 root 级排除，
      // 避免「根勾选 + Documents 取消」在 normalize 时被抹成默认三目录全选（P2-31）。
      // 同时按当前授权根过滤，避免用户重新授权到其他目录后残留越界路径。
      const validIncludes: string[] = snapshot.includes.filter((p: string): boolean => SelectionModel.isUnder(p, root));
      const validExcludes: string[] = snapshot.excludes.filter((p: string): boolean => SelectionModel.isUnder(p, root));
      const migrated: RootExpansionResult = migrateRootInclude(
        validIncludes, validExcludes, root, this.rootRepository.defaultIncludes(root));
      this.selection.load(migrated.includes, migrated.excludes);
      this.selection.pruneByExcludedNames(root, this.getExcludeNames());
      return;
    }
    const defaults: string[] = this.rootRepository.defaultIncludes(root);
    this.selection.load(defaults, []);
    this.selection.pruneByExcludedNames(root, this.getExcludeNames());
  }

  isAuthorized(): boolean {
    return this.authorized !== null;
  }

  getAuthorizedPath(): string {
    return this.authorized === null ? '' : this.authorized.path;
  }

  /**
   * 拉起系统 Picker 授权目录；取消返回 false。授权后不提前写盘或开扫，等用户在目录页点保存后再扫。
   * 实际权限模式用 `getAccessMode()` / `hasWriteAccess()` 查询（RO 回退时 authorize 仍返回 true）。
   */
  async authorize(): Promise<boolean> {
    let root: AuthorizedRoot | null = null;
    try {
      root = await this.authService.pickRoot();
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `authorize failed: code=${e.code}`);
      return false;
    }
    if (root === null) {
      return false;
    }
    await this.authStore.save(root);
    this.authorized = root;
    this.accessMode = this.authService.getGrantedMode();
    this.activationState = 'active';
    this.activationNotice = '';
    return true;
  }

  /**
   * 「重新授权写权限」专用入口：返回实际拿到的模式。
   * - 'rw'：确实拿到读写授权，可以提示「写入权限已更新」；
   * - 'ro'：仍只读（RW persist/activate 失败回落），必须如实提示失败，不能假装成功；
   * - ''：用户取消 Picker 或授权失败。
   */
  async ensureWritePermission(): Promise<RootAccessMode | ''> {
    const ok: boolean = await this.authorize();
    if (!ok) {
      return '';
    }
    return this.accessMode;
  }

  /** 最近一次实际拿到的权限模式（未授权时视为只读）。 */
  getAccessMode(): RootAccessMode {
    return this.authorized === null ? 'ro' : this.accessMode;
  }

  /** 是否真正持有 RW 授权（只有 true 才能移入回收站，避免只读回退下反复失败）。 */
  hasWriteAccess(): boolean {
    return this.authorized !== null && this.accessMode === 'rw';
  }

  /** 冷启动激活状态：'active' | 'revoked' | 'transient_error'；尚未初始化时为空串。 */
  getActivationState(): string {
    return this.activationState;
  }

  /** 瞬时激活失败时的用户可读提示（其余情况为空串）。 */
  getActivationNotice(): string {
    return this.activationNotice;
  }

  getScanRoots(): string[] {
    return this.selection.getIncludes();
  }

  /** 三态勾选产生的路径级排除。 */
  getExcludePaths(): string[] {
    return this.selection.getExcludes();
  }

  /** 目录名级排除（系统固定 + 默认项中已启用的 + 清理后的用户自定义项）。 */
  getExcludeNames(): string[] {
    const safeCustom: string[] = ExcludePolicy.sanitizeCustomNames(
      this.customExcludeNames, this.getAuthorizedPath(), this.disabledDefaults);
    return ExcludePolicy.effectiveNames(this.disabledDefaults, safeCustom);
  }

  getSelectedCount(): number {
    return this.selection.getIncludes().length;
  }

  /**
   * 一次取全引擎需要的扫描参数。
   *
   * 调用方拿它和「上次生效的配置」比较，相同就不重扫——这是避免
   * 「进目录页看一眼又返回」触发全量重扫的唯一依据，所以三项必须同源取自同一时刻。
   */
  getScanConfig(): ScanConfig {
    return ScanConfig.of(
      this.getScanRoots(),
      this.getExcludeNames(),
      this.getExcludePaths()
    );
  }
}
