import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from '../common/constants/AppConfig';
import { AuthorizedRoot } from '../data/model/AuthorizedRoot';
import { RootAuthStore } from '../data/repository/RootAuthStore';
import { ScanRootRepository } from '../data/repository/ScanRootRepository';
import { SelectionSnapshot, SelectionStore } from '../data/repository/SelectionStore';
import { RootAuthService } from '../data/service/RootAuthService';
import { ExcludePolicy } from './ExcludePolicy';
import { expandRootInclude } from './RootExpansion';
import { ScanConfig } from './ScanConfig';
import { SelectionModel } from './SelectionModel';

/**
 * 领域层：把「授权根」「勾选结果」「排除名单」组合成引擎需要的扫描参数。
 * 授权来自 Picker 持久化，范围来自目录树勾选，排除名单来自默认开关 + 自定义项。
 */
export class ScanRootManager {
  private readonly authStore: RootAuthStore;
  private readonly selectionStore: SelectionStore;
  private readonly authService: RootAuthService;
  private readonly rootRepository: ScanRootRepository = new ScanRootRepository();
  private readonly selection: SelectionModel = new SelectionModel();
  private authorized: AuthorizedRoot | null = null;
  /** 本次冷启动是否为首次自动授权（用于首次授权后引导用户确认个人目录下的索引范围）。 */
  private freshlyAuthorized: boolean = false;
  private customExcludeNames: string[] = [];
  private disabledDefaults: string[] = [];

  constructor(context: common.UIAbilityContext) {
    this.authStore = new RootAuthStore(context);
    this.selectionStore = new SelectionStore(context);
    this.authService = new RootAuthService(context);
  }

  /**
   * 冷启动：
   * 1. 已有持久化授权 → 静默 `activatePermission`，零弹窗直接进入搜索；
   * 2. 无授权或持久化权限失效 → 保持未授权状态（`authorized = null`），
   *    由上层先展示 HDS 授权引导小弹窗向用户说明原因，待用户点击「前往授权」再拉起 Picker。
   */
  async initialize(): Promise<void> {
    this.freshlyAuthorized = false;
    this.authorized = await this.authStore.load();
    if (this.authorized !== null) {
      const activated: boolean = await this.authService.activate(this.authorized.uri);
      if (!activated) {
        hilog.warn(LOG_DOMAIN, LOG_TAG, 'persisted root permission expired, require re-auth');
        this.authorized = null;
      }
    }
    await this.reloadSelection();
  }

  /** 是否在本次冷启动刚刚完成首次授权。 */
  isFreshlyAuthorized(): boolean {
    return this.freshlyAuthorized;
  }

  /** 目录页保存后重新加载勾选结果与名单开关。 */
  async reloadSelection(): Promise<void> {
    const snapshot: SelectionSnapshot = await this.selectionStore.load();
    this.customExcludeNames = snapshot.customExcludeNames;
    this.disabledDefaults = snapshot.disabledDefaults;
    // 只认「用户是否提交过」，不认数组是否为空：空选择是合法结果（清空范围），
    // 若按长度判断会被误当成首次使用而回落成默认三目录。
    if (snapshot.saved) {
      // 根不再作为可选项：旧数据里的 includes=[根] 在这里展开成默认子目录，
      // 与目录页保持同一套规则，否则两边算出的扫描参数会不一致。
      const root: string = this.getAuthorizedPath();
      this.selection.load(
        expandRootInclude(snapshot.includes, root, this.rootRepository.defaultIncludes(root)),
        snapshot.excludes
      );
      return;
    }
    const defaults: string[] = this.authorized === null
      ? []
      : this.rootRepository.defaultIncludes(this.authorized.path);
    this.selection.load(defaults, []);
  }

  isAuthorized(): boolean {
    return this.authorized !== null;
  }

  getAuthorizedPath(): string {
    return this.authorized === null ? '' : this.authorized.path;
  }

  /** 拉起 Picker 授权目录；取消返回 false。 */
  async authorize(): Promise<boolean> {
    let root: AuthorizedRoot | null = null;
    try {
      root = await this.authService.pickRoot();
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `authorize failed: ${e.code}`);
      return false;
    }
    if (root === null) {
      return false;
    }
    await this.authStore.save(root);
    this.authorized = root;
    const defaults: string[] = this.rootRepository.defaultIncludes(root.path);
    this.selection.load(defaults, []);
    await this.selectionStore.save({
      includes: defaults,
      excludes: [],
      customExcludeNames: this.customExcludeNames,
      disabledDefaults: this.disabledDefaults,
      saved: true,
    });
    return true;
  }

  getScanRoots(): string[] {
    return this.selection.getIncludes();
  }

  /** 三态勾选产生的路径级排除。 */
  getExcludePaths(): string[] {
    return this.selection.getExcludes();
  }

  /** 目录名级排除（默认项中已启用的 + 用户自定义项）。 */
  getExcludeNames(): string[] {
    return ExcludePolicy.effectiveNames(this.disabledDefaults, this.customExcludeNames);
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
