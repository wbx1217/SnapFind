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
   * 2. 无授权或持久化权限失效 → 不在冷启动阶段强拉系统 `DocumentViewPicker`（避免抢占首屏焦点
   *    导致启动异常及违反应用市场隐私规范），改为稳定展示主界面「立即授权」引导卡，
   *    由用户主动点击后再拉起系统授权弹窗并打开目录范围抽屉。
   */
  async initialize(): Promise<void> {
    this.freshlyAuthorized = false;
    this.authorized = await this.authStore.load();
    if (this.authorized !== null) {
      const activated: boolean = await this.authService.activate(this.authorized.uri);
      if (!activated) {
        hilog.warn(LOG_DOMAIN, LOG_TAG, 'persisted root permission expired, waiting for user re-auth');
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
    // 未授权（或持久化权限已失效）时，清空当前内存勾选，避免侧边栏与引擎残留旧目录。
    if (this.authorized === null) {
      this.selection.load([], []);
      return;
    }
    const root: string = this.authorized.path;
    // 只认「用户是否提交过」，不认数组是否为空：空选择是合法结果（清空范围），
    // 若按长度判断会被误当成首次使用而回落成默认三目录。
    if (snapshot.saved) {
      // 根不再作为可选项：旧数据里的 includes=[根] 在这里展开成默认子目录，
      // 与目录页保持同一套规则，否则两边算出的扫描参数会不一致。
      // 同时按当前授权根过滤，避免用户重新授权到其他目录后残留越界路径。
      const expanded: string[] = expandRootInclude(
        snapshot.includes,
        root,
        this.rootRepository.defaultIncludes(root)
      );
      const validIncludes: string[] = expanded.filter((p: string): boolean => SelectionModel.isUnder(p, root));
      const validExcludes: string[] = snapshot.excludes.filter((p: string): boolean => SelectionModel.isUnder(p, root));
      this.selection.load(validIncludes, validExcludes);
      return;
    }
    const defaults: string[] = this.rootRepository.defaultIncludes(root);
    this.selection.load(defaults, []);
  }

  isAuthorized(): boolean {
    return this.authorized !== null;
  }

  getAuthorizedPath(): string {
    return this.authorized === null ? '' : this.authorized.path;
  }

  /** 拉起系统 Picker 授权目录；取消返回 false。授权后不提前写盘或开扫，等用户在目录页点保存后再扫。 */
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
