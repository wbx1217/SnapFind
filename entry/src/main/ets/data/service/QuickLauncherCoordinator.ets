import { common, StartOptions, Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { display, promptAction, window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN } from '../../common/constants/AppConfig';
import { DEFAULT_HOTKEY_CANDIDATES, HotkeySpec, hotkeysConflict, isBoundHotkeyLabel } from '../../domain/QuickLauncherPolicy';
import {
  DismissReason,
  HandoffPayload,
  QUICK_HEIGHT_ZERO_VP,
  QUICK_WINDOW_WIDTH_VP,
  QuickSessionState,
  ReinvokeDecision,
  clampQuickHeightVp,
  computeQuickMaxHeightVp,
  computeQuickTopVp
} from '../../domain/QuickSessionState';
import { LauncherPrefsStore } from '../repository/LauncherPrefsStore';
import { SearchRepository } from '../repository/SearchRepository';
import { GlobalHotkeyService, HotkeyBindResult } from './GlobalHotkeyService';
import { StatusBarTrayService } from './StatusBarTrayService';

const TAG: string = 'QuickLauncherCoordinator';

/**
 * 全局快速启动器与主窗口的顶层编排协调器。
 *
 * 职责：
 * - 串联 LauncherPrefsStore / GlobalHotkeyService / StatusBarTrayService / QuickSessionState；
 * - 统一管理双 UIAbility 的 hideAbility / showAbility 与动态窗口高度缩放；
 * - 提供主窗交接（Handoff）、主窗同步移除（onPathRemoved）与托盘重新扫描的事件路由。
 */
export class QuickLauncherCoordinator {
  private static initialized: boolean = false;
  private static mainContext: common.UIAbilityContext | null = null;
  private static mainWindow: window.Window | null = null;
  private static quickContext: common.UIAbilityContext | null = null;
  private static quickWindow: window.Window | null = null;
  private static quickVisible: boolean = false;
  /** 窗口最近一次是否处于 WINDOW_ACTIVE（用于识别“抑制期间失焦，释放抑制后仍失焦”的补收起）。 */
  private static quickWindowActive: boolean = false;
  private static pendingBlurTimer: number = -1;
  private static mainHiddenInTray: boolean = false;
  private static closeToTray: boolean = true;
  private static trayReady: boolean = false;
  private static trayHintShown: boolean = false;
  private static trayOpSeq: number = 0;
  private static customHotkey: HotkeySpec | null = null;
  private static lastHeightVp: number = -1;
  private static lastDensity: number = -1;
  private static desiredHeightVp: number = QUICK_HEIGHT_ZERO_VP;
  private static centerPending: boolean = false;
  private static heightOpSeq: number = 0;
  private static heightOpChain: Promise<void> = Promise.resolve();

  private static prefsStore: LauncherPrefsStore | null = null;
  private static hotkeyService: GlobalHotkeyService = new GlobalHotkeyService();
  private static trayService: StatusBarTrayService = new StatusBarTrayService();
  private static sessionState: QuickSessionState = new QuickSessionState();
  /**
   * 索引作用域/权限代际：主窗成功应用扫描范围、清空或撤权后递增；
   * 供隐藏保留（不销毁）的快搜窗判断缓存命中是否已过期，不能继续展示/操作旧作用域结果。
   */
  private static indexScopeEpoch: number = 0;
  /** 快搜缓存是否已因作用域变化而过期（由下一次激活时的 consumeQuickCacheStale 一次性消费）。 */
  private static quickCacheStale: boolean = false;
  /** 快搜隐藏期间索引修订号是否发生变化（10s 记忆窗内重新唤起时静默补查一次，避免显示旧缓存）。 */
  private static quickRevisionDirty: boolean = false;

  private static onQuickActivatedCb: ((decision: ReinvokeDecision) => void) | null = null;
  private static hasQuickInputCb: (() => boolean) | null = null;
  private static onQuickIndexRevisionCb: ((revision: number) => void) | null = null;
  private static onHandoffCb: ((payload: HandoffPayload) => void) | null = null;
  private static onRescanCb: (() => void) | null = null;
  private static onPrefsChangedCb: (() => void) | null = null;
  private static onPathRemovedCb: ((path: string, isDir: boolean) => void) | null = null;
  private static onSilentRefreshCb: (() => void) | null = null;
  private static pendingHandoff: HandoffPayload | null = null;
  private static idleTrimTimer: number = -1;

  /** 退后台/隐藏至托盘后延迟 3 秒释放运行期缓存与只读 mmap 干净页，及时压低常驻 RSS。 */
  static scheduleIdleTrim(): void {
    QuickLauncherCoordinator.cancelIdleTrim();
    QuickLauncherCoordinator.idleTrimTimer = setTimeout(() => {
      QuickLauncherCoordinator.idleTrimTimer = -1;
      if (!QuickLauncherCoordinator.quickVisible) {
        SearchRepository.trimMemory();
      }
    }, 3_000);
  }

  static cancelIdleTrim(): void {
    if (QuickLauncherCoordinator.idleTrimTimer >= 0) {
      clearTimeout(QuickLauncherCoordinator.idleTrimTimer);
      QuickLauncherCoordinator.idleTrimTimer = -1;
    }
  }

  static async init(context: common.UIAbilityContext, mainWin: window.Window): Promise<void> {
    QuickLauncherCoordinator.mainContext = context;
    QuickLauncherCoordinator.mainWindow = mainWin;
    if (QuickLauncherCoordinator.initialized) {
      return;
    }
    QuickLauncherCoordinator.initialized = true;

    try {
      const store = new LauncherPrefsStore(context);
      QuickLauncherCoordinator.prefsStore = store;
      await store.initialize();
      const prefs = await store.readAll();
      QuickLauncherCoordinator.closeToTray = prefs.closeToTray;
      const alreadyShownInSession: boolean = QuickLauncherCoordinator.trayHintShown;
      QuickLauncherCoordinator.trayHintShown = alreadyShownInSession || prefs.trayHintShown;
      if (alreadyShownInSession && !prefs.trayHintShown) {
        store.saveTrayHintShown(true);
      }
      QuickLauncherCoordinator.customHotkey = prefs.customHotkey;

      await QuickLauncherCoordinator.hotkeyService.registerBest(prefs.customHotkey, () => {
        QuickLauncherCoordinator.toggleQuickSearch();
      });

      // 仅在开启「关闭主窗口时隐藏到托盘」时注册状态栏托盘图标，关闭时不留遗留图标。
      if (QuickLauncherCoordinator.closeToTray) {
        await QuickLauncherCoordinator.ensureTrayRegistered(context);
      }
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, TAG, 'init failed: code=%{public}d', e.code);
    }

    if (QuickLauncherCoordinator.onPrefsChangedCb) {
      QuickLauncherCoordinator.onPrefsChangedCb();
    }
  }

  /** 注册/同步托盘并返回真实就绪状态；失败不会抛异常。 */
  private static async ensureTrayRegistered(context: common.UIAbilityContext): Promise<boolean> {
    const ok = await QuickLauncherCoordinator.trayService.init(
      context,
      QuickLauncherCoordinator.hotkeyService.getActiveLabel(),
      {
        onOpenMain: () => QuickLauncherCoordinator.openMainWindow(),
        onQuickSearch: () => QuickLauncherCoordinator.showQuickSearch(),
        onRescan: () => QuickLauncherCoordinator.triggerRescan(),
        onReadyChanged: (ready: boolean) => {
          QuickLauncherCoordinator.trayReady = ready;
        }
      }
    );
    QuickLauncherCoordinator.trayReady = QuickLauncherCoordinator.trayService.isReady();
    if (!ok) {
      hilog.warn(LOG_DOMAIN, TAG, 'tray not ready: %{public}s', QuickLauncherCoordinator.trayService.getLastError());
    }
    return QuickLauncherCoordinator.trayReady;
  }

  /** 托盘是否真实就绪（图标已成功注册）；关闭主窗隐藏到托盘前必须为 true。 */
  static isTrayReady(): boolean {
    return QuickLauncherCoordinator.trayReady && QuickLauncherCoordinator.trayService.isReady();
  }

  static getTrayErrorText(): string {
    return QuickLauncherCoordinator.trayService.getLastError();
  }

  static isCloseToTrayEnabled(): boolean {
    return QuickLauncherCoordinator.closeToTray;
  }

  /** 关闭主窗是否可以安全隐藏至托盘：偏好开启且托盘真实就绪。 */
  static canHideMainToTray(): boolean {
    return QuickLauncherCoordinator.closeToTray && QuickLauncherCoordinator.isTrayReady();
  }

  /** 提供主工作台 UIAbilityContext，确保文件打开/系统错误弹窗等宿主在大窗口而非迷你浮窗内。 */
  static getMainContext(): common.UIAbilityContext | null {
    return QuickLauncherCoordinator.mainContext;
  }

  static getActiveHotkeySpec(): HotkeySpec | null {
    return QuickLauncherCoordinator.hotkeyService.getActiveSpec();
  }

  static getActiveHotkeyLabel(): string {
    return QuickLauncherCoordinator.hotkeyService.getActiveLabel();
  }

  /** 当前是否使用非首个默认候选（预设或旧版自定义）热键，用于设置页显示「恢复默认」。 */
  static isUsingNonDefaultHotkey(): boolean {
    if (QuickLauncherCoordinator.customHotkey === null) {
      return false;
    }
    return !hotkeysConflict(QuickLauncherCoordinator.customHotkey, DEFAULT_HOTKEY_CANDIDATES[0]);
  }

  /**
   * 持久化「关闭主窗时隐藏到托盘」偏好，并同步状态栏托盘图标：
   * - 开启时立即注册托盘图标；
   * - 关闭时立即移除托盘图标，不留遗留图标。
   */
  static async setCloseToTray(enabled: boolean): Promise<void> {
    const seq: number = ++QuickLauncherCoordinator.trayOpSeq;
    QuickLauncherCoordinator.closeToTray = enabled;
    if (QuickLauncherCoordinator.prefsStore) {
      await QuickLauncherCoordinator.prefsStore.saveCloseToTray(enabled);
    }
    if (seq !== QuickLauncherCoordinator.trayOpSeq) {
      return;
    }
    if (enabled) {
      if (QuickLauncherCoordinator.mainContext) {
        await QuickLauncherCoordinator.ensureTrayRegistered(QuickLauncherCoordinator.mainContext);
      }
    } else {
      await QuickLauncherCoordinator.trayService.destroyAsync();
      QuickLauncherCoordinator.trayReady = false;
    }
    if (seq === QuickLauncherCoordinator.trayOpSeq && QuickLauncherCoordinator.onPrefsChangedCb) {
      QuickLauncherCoordinator.onPrefsChangedCb();
    }
  }

  /** 托盘注册失败后由设置页手动重试。 */
  static async retryTrayRegistration(): Promise<boolean> {
    if (!QuickLauncherCoordinator.mainContext) {
      return false;
    }
    const ok = await QuickLauncherCoordinator.ensureTrayRegistered(QuickLauncherCoordinator.mainContext);
    if (QuickLauncherCoordinator.onPrefsChangedCb) {
      QuickLauncherCoordinator.onPrefsChangedCb();
    }
    return ok;
  }

  /** 切换到某个预设热键（也兼容旧版自定义热键）；失败时由 GlobalHotkeyService 自动保留/回滚原热键。 */
  static async updateCustomHotkey(spec: HotkeySpec): Promise<HotkeyBindResult> {
    const res = await QuickLauncherCoordinator.hotkeyService.rebind(spec);
    if (res.ok && res.activeSpec) {
      const isDefaultFirst: boolean = hotkeysConflict(res.activeSpec, DEFAULT_HOTKEY_CANDIDATES[0]);
      QuickLauncherCoordinator.customHotkey = isDefaultFirst ? null : res.activeSpec;
      if (QuickLauncherCoordinator.prefsStore) {
        await QuickLauncherCoordinator.prefsStore.saveCustomHotkey(QuickLauncherCoordinator.customHotkey);
      }
      QuickLauncherCoordinator.trayService.updateHotkeyLabel(res.activeSpec.label);
      if (QuickLauncherCoordinator.onPrefsChangedCb) {
        QuickLauncherCoordinator.onPrefsChangedCb();
      }
    }
    return res;
  }

  /**
   * 恢复默认热键：
   * - 只有在默认候选成功注册后才清空并持久化 customHotkey；
   * - 若默认候选全部失败，回滚到先前可用的热键并保留原偏好，绝不丢失恢复入口。
   */
  static async resetDefaultHotkey(): Promise<HotkeyBindResult> {
    const trigger = (): void => {
      QuickLauncherCoordinator.toggleQuickSearch();
    };
    const prevSpec: HotkeySpec | null = QuickLauncherCoordinator.hotkeyService.getActiveSpec();
    const prevCustom: HotkeySpec | null = QuickLauncherCoordinator.customHotkey;
    QuickLauncherCoordinator.hotkeyService.unregister();
    const res = await QuickLauncherCoordinator.hotkeyService.registerBest(null, trigger);
    if (res.ok && res.activeSpec) {
      QuickLauncherCoordinator.customHotkey = null;
      if (QuickLauncherCoordinator.prefsStore) {
        await QuickLauncherCoordinator.prefsStore.saveCustomHotkey(null);
      }
      QuickLauncherCoordinator.trayService.updateHotkeyLabel(res.activeSpec.label);
      if (QuickLauncherCoordinator.onPrefsChangedCb) {
        QuickLauncherCoordinator.onPrefsChangedCb();
      }
      return res;
    }

    // 失败回滚：恢复先前热键与自定义偏好（此前未改持久化，因此无需重写）。
    let rollbackOk: boolean = false;
    if (prevSpec !== null) {
      rollbackOk = QuickLauncherCoordinator.hotkeyService.bindExact(prevSpec, trigger).ok;
    }
    QuickLauncherCoordinator.customHotkey = prevCustom;
    QuickLauncherCoordinator.trayService.updateHotkeyLabel(QuickLauncherCoordinator.hotkeyService.getActiveLabel());
    if (QuickLauncherCoordinator.onPrefsChangedCb) {
      QuickLauncherCoordinator.onPrefsChangedCb();
    }
    const baseMsg: string = res.errorMessage ? res.errorMessage : '默认热键均被占用';
    let errorMessage: string = baseMsg;
    if (prevSpec !== null) {
      errorMessage = rollbackOk ? `${baseMsg}，已保留原热键` : `${baseMsg}，且原热键恢复失败`;
    }
    return {
      ok: false,
      activeSpec: QuickLauncherCoordinator.hotkeyService.getActiveSpec(),
      errorCode: res.errorCode,
      errorMessage
    };
  }

  static setQuickCallbacks(
    onActivated: ((decision: ReinvokeDecision) => void) | null,
    hasInput: (() => boolean) | null,
    onIndexRevision: ((revision: number) => void) | null = null
  ): void {
    QuickLauncherCoordinator.onQuickActivatedCb = onActivated;
    QuickLauncherCoordinator.hasQuickInputCb = hasInput;
    QuickLauncherCoordinator.onQuickIndexRevisionCb = onIndexRevision;
  }

  /**
   * 后台静默增量刷新或扫描导致索引修订号变化时，由主窗 ViewModel 通知快搜窗：
   * - 快搜可见时立即派发；
   * - 快搜隐藏时登记 dirty 标记，10s 记忆窗内重新唤起时静默重查，避免展示旧缓存。
   */
  static notifyIndexRevisionChanged(revision: number): void {
    if (!QuickLauncherCoordinator.quickVisible) {
      QuickLauncherCoordinator.quickRevisionDirty = true;
      return;
    }
    const cb = QuickLauncherCoordinator.onQuickIndexRevisionCb;
    if (!cb) {
      return;
    }
    try {
      cb(revision);
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(LOG_DOMAIN, TAG, 'onQuickIndexRevision callback threw: code=%{public}d', e.code);
    }
  }

  /** 消费一次性“隐藏期间索引修订变化”标记。 */
  static consumeQuickRevisionDirty(): boolean {
    if (!QuickLauncherCoordinator.quickRevisionDirty) {
      return false;
    }
    QuickLauncherCoordinator.quickRevisionDirty = false;
    return true;
  }

  /**
   * 主工作台回调注册。
   * @param onHandoff 快速搜索窗无损移交
   * @param onRescan 托盘「重新扫描」
   * @param onPrefsChanged 热键/托盘偏好变化
   * @param onPathRemoved 快搜删除/水合发现失效路径后同步移除主窗与 Treemap 中的对应项（可省略）
   * @param onSilentRefresh 快搜窗唤起时按需触发 60 秒静默增量刷新（可省略）
   */
  static setMainCallbacks(
    onHandoff: ((payload: HandoffPayload) => void) | null,
    onRescan: (() => void) | null,
    onPrefsChanged: (() => void) | null,
    onPathRemoved: ((path: string, isDir: boolean) => void) | null = null,
    onSilentRefresh: (() => void) | null = null
  ): void {
    QuickLauncherCoordinator.onHandoffCb = onHandoff;
    QuickLauncherCoordinator.onRescanCb = onRescan;
    QuickLauncherCoordinator.onPrefsChangedCb = onPrefsChanged;
    QuickLauncherCoordinator.onPathRemovedCb = onPathRemoved;
    QuickLauncherCoordinator.onSilentRefreshCb = onSilentRefresh;
    if (onHandoff && QuickLauncherCoordinator.pendingHandoff) {
      const p = QuickLauncherCoordinator.pendingHandoff;
      QuickLauncherCoordinator.pendingHandoff = null;
      onHandoff(p);
    }
  }

  /** 快搜删除成功（或因文件已不存在从索引移除）后通知主窗同步移除该路径/目录子树并刷新 Treemap。 */
  static notifyPathRemoved(path: string, isDir: boolean): void {
    const cb = QuickLauncherCoordinator.onPathRemovedCb;
    if (!cb) {
      return;
    }
    try {
      cb(path, isDir);
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(LOG_DOMAIN, TAG, 'onPathRemoved callback threw: code=%{public}d', e.code);
    }
  }

  /**
   * 主窗索引作用域变化（扫描范围应用 / 清空 / 撤权）后调用：
   * 递增代际并标记快搜缓存过期。可在快搜窗从未创建时安全调用（仅更新静态状态，不依赖窗口）。
   */
  static notifyIndexScopeChanged(): void {
    QuickLauncherCoordinator.indexScopeEpoch += 1;
    QuickLauncherCoordinator.quickCacheStale = true;
  }

  /** 当前索引作用域代际（诊断/测试用：每次范围变化递增）。 */
  static getIndexScopeEpoch(): number {
    return QuickLauncherCoordinator.indexScopeEpoch;
  }

  /**
   * 快搜窗激活时消费一次性“缓存过期”标记：
   * 返回 true 表示自上次激活以来主窗作用域已变化，调用方必须作废旧缓存并按当前查询重跑；
   * 消费后清除标记，后续普通激活仍走 keep / keep_and_select 缓存保留逻辑。
   */
  static consumeQuickCacheStale(): boolean {
    if (!QuickLauncherCoordinator.quickCacheStale) {
      return false;
    }
    QuickLauncherCoordinator.quickCacheStale = false;
    return true;
  }

  static bindQuickWindow(context: common.UIAbilityContext | null, win: window.Window | null): void {
    QuickLauncherCoordinator.cancelPendingBlurCheck();
    QuickLauncherCoordinator.quickContext = context;
    QuickLauncherCoordinator.quickWindow = win;
    QuickLauncherCoordinator.quickVisible = false;
    QuickLauncherCoordinator.quickWindowActive = false;
    QuickLauncherCoordinator.desiredHeightVp = QUICK_HEIGHT_ZERO_VP;
    QuickLauncherCoordinator.lastHeightVp = -1;
    QuickLauncherCoordinator.lastDensity = -1;
    QuickLauncherCoordinator.centerPending = false;
    QuickLauncherCoordinator.heightOpSeq += 1;
    QuickLauncherCoordinator.sessionState.resetHolds();
  }

  private static cancelPendingBlurCheck(): void {
    if (QuickLauncherCoordinator.pendingBlurTimer >= 0) {
      clearTimeout(QuickLauncherCoordinator.pendingBlurTimer);
      QuickLauncherCoordinator.pendingBlurTimer = -1;
    }
  }

  static holdDismiss(): void {
    QuickLauncherCoordinator.cancelPendingBlurCheck();
    QuickLauncherCoordinator.sessionState.holdDismiss();
  }

  static releaseDismiss(): void {
    QuickLauncherCoordinator.sessionState.releaseDismiss();
    // 若在右键菜单/删除弹窗/快速预览期间窗口已失焦（WINDOW_INACTIVE 被抑制），
    // 释放抑制后延迟 80ms 复核：若焦点回到快搜窗（WINDOW_ACTIVE）则不收起；否则补执行轻点失焦收起。
    if (
      QuickLauncherCoordinator.sessionState.shouldDismissOnBlur() &&
      !QuickLauncherCoordinator.quickWindowActive &&
      QuickLauncherCoordinator.isQuickWindowShowing()
    ) {
      QuickLauncherCoordinator.cancelPendingBlurCheck();
      QuickLauncherCoordinator.pendingBlurTimer = setTimeout(() => {
        QuickLauncherCoordinator.pendingBlurTimer = -1;
        if (
          QuickLauncherCoordinator.sessionState.shouldDismissOnBlur() &&
          !QuickLauncherCoordinator.quickWindowActive &&
          QuickLauncherCoordinator.isQuickWindowShowing()
        ) {
          QuickLauncherCoordinator.hideQuickSearch('light_dismiss');
        }
      }, 80);
    }
  }

  static shouldDismissOnBlur(): boolean {
    return QuickLauncherCoordinator.sessionState.shouldDismissOnBlur();
  }

  static isQuickVisible(): boolean {
    return QuickLauncherCoordinator.quickVisible;
  }

  private static isQuickWindowShowing(): boolean {
    if (QuickLauncherCoordinator.quickVisible) {
      return true;
    }
    const win = QuickLauncherCoordinator.quickWindow;
    if (!win) {
      return false;
    }
    try {
      return win.isWindowShowing();
    } catch (_err) {
      return false;
    }
  }

  static notifyQuickActivated(): void {
    QuickLauncherCoordinator.quickWindowActive = true;
    QuickLauncherCoordinator.cancelPendingBlurCheck();
    if (QuickLauncherCoordinator.quickVisible) {
      return;
    }
    QuickLauncherCoordinator.cancelIdleTrim();
    QuickLauncherCoordinator.quickVisible = true;
    const hasInput = QuickLauncherCoordinator.hasQuickInputCb ? QuickLauncherCoordinator.hasQuickInputCb() : false;
    const decision = QuickLauncherCoordinator.sessionState.decideReinvoke(Date.now(), hasInput);
    if (QuickLauncherCoordinator.onQuickActivatedCb) {
      QuickLauncherCoordinator.onQuickActivatedCb(decision);
    }
    if (QuickLauncherCoordinator.onSilentRefreshCb) {
      try {
        QuickLauncherCoordinator.onSilentRefreshCb();
      } catch (err) {
        const e = err as BusinessError;
        hilog.warn(LOG_DOMAIN, TAG, 'onSilentRefresh callback threw: code=%{public}d', e.code);
      }
    }
  }

  /** 由 QuickSearchAbility 在 WINDOW_INACTIVE 时调用：同步失焦态并在未受抑制时立即收起。 */
  static notifyQuickBlurred(): void {
    QuickLauncherCoordinator.quickWindowActive = false;
    if (QuickLauncherCoordinator.sessionState.shouldDismissOnBlur()) {
      QuickLauncherCoordinator.hideQuickSearch('light_dismiss');
    }
  }

  static toggleQuickSearch(): void {
    if (QuickLauncherCoordinator.quickVisible && QuickLauncherCoordinator.quickContext) {
      QuickLauncherCoordinator.hideQuickSearch('hotkey_toggle');
    } else {
      QuickLauncherCoordinator.showQuickSearch();
    }
  }

  static showQuickSearch(): void {
    if (QuickLauncherCoordinator.quickContext) {
      QuickLauncherCoordinator.quickContext.showAbility().then(() => {
        QuickLauncherCoordinator.notifyQuickActivated();
      }).catch((err: BusinessError) => {
        hilog.warn(LOG_DOMAIN, TAG, 'quickContext.showAbility failed: code=%{public}d, fallback startAbility', err.code);
        QuickLauncherCoordinator.startQuickSearchAbility();
      });
      return;
    }
    QuickLauncherCoordinator.startQuickSearchAbility();
  }

  private static startQuickSearchAbility(): void {
    const ctx = QuickLauncherCoordinator.mainContext;
    if (!ctx) {
      return;
    }
    const want: Want = {
      bundleName: ctx.abilityInfo.bundleName,
      abilityName: 'QuickSearchAbility'
    };
    const options: StartOptions = {};
    try {
      const disp: display.Display | null = QuickLauncherCoordinator.resolveDisplayForWindow(QuickLauncherCoordinator.mainWindow);
      if (disp !== null) {
        const density = disp.densityPixels > 0 ? disp.densityPixels : 2;
        const displayHeightVp = QuickLauncherCoordinator.getDisplayHeightVp(disp);
        const widthPx = Math.round(QUICK_WINDOW_WIDTH_VP * density);
        const heightPx = Math.round(QUICK_HEIGHT_ZERO_VP * density);
        // 显式指定窗口所在活跃显示器，避免多屏时落到主屏；初始尺寸上限也按该屏高度计算。
        options.displayId = disp.id;
        options.windowWidth = widthPx;
        options.windowHeight = heightPx;
        options.windowLeft = Math.max(0, Math.round((disp.width - widthPx) / 2));
        options.windowTop = Math.round(computeQuickTopVp(displayHeightVp) * density);
        options.minWindowWidth = QUICK_WINDOW_WIDTH_VP;
        options.maxWindowWidth = QUICK_WINDOW_WIDTH_VP;
        options.minWindowHeight = QUICK_HEIGHT_ZERO_VP;
        options.maxWindowHeight = computeQuickMaxHeightVp(displayHeightVp);
      }
    } catch (_err) {
      // ignore display query failure, QuickSearchAbility will resize as fallback
    }
    ctx.startAbility(want, options).catch((err: BusinessError) => {
      hilog.error(LOG_DOMAIN, TAG, 'startAbility(QuickSearchAbility) failed: code=%{public}d', err.code);
    });
  }

  static hideQuickSearch(reason: DismissReason): void {
    QuickLauncherCoordinator.cancelPendingBlurCheck();
    if (!QuickLauncherCoordinator.isQuickWindowShowing() && reason === 'light_dismiss') {
      return;
    }
    QuickLauncherCoordinator.quickVisible = false;
    QuickLauncherCoordinator.quickWindowActive = false;
    QuickLauncherCoordinator.sessionState.recordDismiss(reason, Date.now());
    QuickLauncherCoordinator.sessionState.resetHolds();

    if (QuickLauncherCoordinator.quickContext) {
      QuickLauncherCoordinator.quickContext.hideAbility().catch((err: BusinessError) => {
        hilog.warn(LOG_DOMAIN, TAG, 'quickContext.hideAbility failed: code=%{public}d', err.code);
        if (QuickLauncherCoordinator.quickWindow) {
          QuickLauncherCoordinator.quickWindow.minimize().catch(() => {});
        }
      });
    } else if (QuickLauncherCoordinator.quickWindow) {
      QuickLauncherCoordinator.quickWindow.minimize().catch(() => {});
    }

    // 主窗仍在托盘隐藏时，收起快速搜索窗后重新预约 15 秒闲置内存回收
    if (QuickLauncherCoordinator.mainHiddenInTray) {
      QuickLauncherCoordinator.scheduleIdleTrim();
    }
  }

  /**
   * 解析窗口所在/目标显示器：
   * 优先使用 WindowProperties.displayId + display.getDisplayByIdSync（多屏下跟随活跃窗口所在屏），
   * 仅在 API 不可用/取不到时回退 getDefaultDisplaySync（此时无法感知多屏，属尽力而为的降级路径）。
   */
  static resolveDisplayForWindow(win: window.Window | null): display.Display | null {
    if (win !== null) {
      try {
        const props = win.getWindowProperties();
        const displayId = props.displayId;
        if (typeof displayId === 'number' && displayId >= 0) {
          return display.getDisplayByIdSync(displayId);
        }
      } catch (_err) {
        // fall through to default display
      }
    }
    try {
      return display.getDefaultDisplaySync();
    } catch (_err) {
      return null;
    }
  }

  /**
   * 显示器可用高度（vp）：优先 availableHeight（扣除任务栏/系统栏等不可用区域），否则回退 height。
   * 小屏上限与顶部定位都基于它计算，确保浮窗底部真正落在可点击区域内。
   */
  static getDisplayHeightVp(disp: display.Display): number {
    const density = disp.densityPixels > 0 ? disp.densityPixels : 2;
    const heightPx = disp.availableHeight > 0 ? disp.availableHeight : disp.height;
    return heightPx > 0 ? heightPx / density : 900;
  }

  /** 当前显示器允许的浮窗最大高度（vp，已含 640vp 与 ~72% 显示高度上限）。 */
  static getQuickMaxHeightVp(): number {
    const disp = QuickLauncherCoordinator.resolveDisplayForWindow(
      QuickLauncherCoordinator.quickWindow ?? QuickLauncherCoordinator.mainWindow
    );
    const displayHeightVp: number = disp !== null ? QuickLauncherCoordinator.getDisplayHeightVp(disp) : 900;
    return computeQuickMaxHeightVp(displayHeightVp);
  }

  /** 最近一次请求的目标高度（可能尚未应用/尚未被显示器上限夹紧）。 */
  static getDesiredQuickHeightVp(): number {
    return QuickLauncherCoordinator.desiredHeightVp;
  }

  /**
   * 根据视觉阶段与结果条数同步缩放浮窗高度（保持宽度不变；forceCenter 时在活跃显示器上重新居中）。
   * 目标高度始终记录为最新期望值，由串行几何任务按当时显示器上限夹紧后应用，
   * 避免 setWindowLimits 等异步回调把已展开的窗口压回 56vp。
   */
  static resizeQuickWindow(heightVp: number, forceCenter: boolean = false): Promise<void> {
    const rounded = Number.isFinite(heightVp)
      ? Math.max(QUICK_HEIGHT_ZERO_VP, Math.round(heightVp))
      : QUICK_HEIGHT_ZERO_VP;
    QuickLauncherCoordinator.desiredHeightVp = rounded;
    if (forceCenter) {
      QuickLauncherCoordinator.centerPending = true;
    }
    const seq: number = ++QuickLauncherCoordinator.heightOpSeq;
    QuickLauncherCoordinator.heightOpChain = QuickLauncherCoordinator.heightOpChain.then(async (): Promise<void> => {
      if (seq !== QuickLauncherCoordinator.heightOpSeq) {
        return;
      }
      await QuickLauncherCoordinator.applyQuickWindowGeometry();
    }).catch((err: BusinessError) => {
      hilog.warn(LOG_DOMAIN, TAG, 'resizeQuickWindow failed: code=%{public}d', err.code);
    });
    return QuickLauncherCoordinator.heightOpChain;
  }

  private static async applyQuickWindowGeometry(): Promise<void> {
    const win = QuickLauncherCoordinator.quickWindow;
    if (!win) {
      return;
    }
    const disp: display.Display | null = QuickLauncherCoordinator.resolveDisplayForWindow(win);
    if (disp === null) {
      return;
    }
    const density = disp.densityPixels > 0 ? disp.densityPixels : 2;
    const displayHeightVp = QuickLauncherCoordinator.getDisplayHeightVp(disp);
    const maxHeightVp = computeQuickMaxHeightVp(displayHeightVp);
    const targetVp = clampQuickHeightVp(QuickLauncherCoordinator.desiredHeightVp, maxHeightVp);
    const widthPx = Math.round(QUICK_WINDOW_WIDTH_VP * density);
    const heightPx = Math.round(targetVp * density);
    const needResize = targetVp !== QuickLauncherCoordinator.lastHeightVp ||
      density !== QuickLauncherCoordinator.lastDensity;
    const needCenter = QuickLauncherCoordinator.centerPending;
    if (!needResize && !needCenter) {
      return;
    }
    if (needResize) {
      QuickLauncherCoordinator.lastHeightVp = targetVp;
      try {
        await win.resize(widthPx, heightPx);
        QuickLauncherCoordinator.lastDensity = density;
      } catch (err) {
        // 允许下一次几何请求（如 setWindowLimits 完成后的回调）重试。
        QuickLauncherCoordinator.lastHeightVp = -1;
        QuickLauncherCoordinator.lastDensity = -1;
        const e = err as BusinessError;
        hilog.warn(LOG_DOMAIN, TAG, 'resize quickWindow failed: code=%{public}d', e.code);
        return;
      }
    }
    if (needCenter) {
      QuickLauncherCoordinator.centerPending = false;
      const leftPx = Math.max(0, Math.round((disp.width - widthPx) / 2));
      const topPx = Math.round(computeQuickTopVp(displayHeightVp) * density);
      try {
        await win.moveWindowTo(leftPx, topPx);
      } catch (err) {
        const e = err as BusinessError;
        hilog.warn(LOG_DOMAIN, TAG, 'recenter quickWindow failed: code=%{public}d', e.code);
      }
    }
  }

  static handoffToMain(payload: HandoffPayload): void {
    QuickLauncherCoordinator.hideQuickSearch('handoff');
    QuickLauncherCoordinator.openMainWindow();
    if (QuickLauncherCoordinator.onHandoffCb) {
      QuickLauncherCoordinator.onHandoffCb(payload);
    } else {
      QuickLauncherCoordinator.pendingHandoff = payload;
    }
  }

  static openMainWindow(): void {
    QuickLauncherCoordinator.mainHiddenInTray = false;
    QuickLauncherCoordinator.cancelIdleTrim();
    const ctx = QuickLauncherCoordinator.mainContext;
    if (!ctx) {
      return;
    }
    ctx.showAbility().catch((err: BusinessError) => {
      hilog.warn(LOG_DOMAIN, TAG, 'mainContext.showAbility failed: code=%{public}d, fallback startAbility', err.code);
      const want: Want = {
        bundleName: ctx.abilityInfo.bundleName,
        abilityName: 'EntryAbility'
      };
      ctx.startAbility(want).catch((e2: BusinessError) => {
        hilog.error(LOG_DOMAIN, TAG, 'openMainWindow startAbility failed: code=%{public}d', e2.code);
      });
    });
  }

  /**
   * 将主窗隐藏至托盘。
   * 仅当 closeToTray 开启且托盘真实就绪时才执行；否则返回 false（调用方必须允许主窗正常关闭，避免“失联”）。
   */
  static hideMainToTray(): boolean {
    if (!QuickLauncherCoordinator.canHideMainToTray()) {
      hilog.warn(LOG_DOMAIN, TAG,
        'hideMainToTray skipped: closeToTray=%{public}s trayReady=%{public}s',
        QuickLauncherCoordinator.closeToTray ? 'true' : 'false',
        QuickLauncherCoordinator.isTrayReady() ? 'true' : 'false');
      return false;
    }
    QuickLauncherCoordinator.mainHiddenInTray = true;
    QuickLauncherCoordinator.scheduleIdleTrim();
    if (!QuickLauncherCoordinator.trayHintShown) {
      QuickLauncherCoordinator.trayHintShown = true;
      if (QuickLauncherCoordinator.prefsStore) {
        QuickLauncherCoordinator.prefsStore.saveTrayHintShown(true);
      }
      if (QuickLauncherCoordinator.mainWindow) {
        try {
          const spec: HotkeySpec | null = QuickLauncherCoordinator.hotkeyService.getActiveSpec();
          const hint = spec !== null && isBoundHotkeyLabel(spec.label)
            ? `已收至右上角托盘，按 ${spec.label} 可随时快搜`
            : '已收至右上角托盘，点击托盘图标可重新打开';
          QuickLauncherCoordinator.mainWindow.getUIContext().getPromptAction().showToast({
            message: hint,
            duration: 2800,
            showMode: promptAction.ToastShowMode.TOP_MOST
          });
        } catch (_err) {
          // ignore
        }
      }
    }
    const ctx = QuickLauncherCoordinator.mainContext;
    if (ctx) {
      ctx.hideAbility().catch((err: BusinessError) => {
        hilog.warn(LOG_DOMAIN, TAG, 'mainContext.hideAbility failed: code=%{public}d, fallback minimize', err.code);
        if (QuickLauncherCoordinator.mainWindow) {
          QuickLauncherCoordinator.mainWindow.minimize().catch(() => {});
        }
      });
      return true;
    }
    if (QuickLauncherCoordinator.mainWindow) {
      QuickLauncherCoordinator.mainWindow.minimize().catch(() => {});
      return true;
    }
    return false;
  }

  private static triggerRescan(): void {
    if (QuickLauncherCoordinator.onRescanCb) {
      QuickLauncherCoordinator.onRescanCb();
    }
  }

  static async cleanupAsync(): Promise<void> {
    QuickLauncherCoordinator.cancelIdleTrim();
    QuickLauncherCoordinator.hotkeyService.destroy();
    await QuickLauncherCoordinator.trayService.destroyAsync();
    QuickLauncherCoordinator.trayReady = false;
    QuickLauncherCoordinator.sessionState.resetHolds();
    QuickLauncherCoordinator.centerPending = false;
    QuickLauncherCoordinator.desiredHeightVp = QUICK_HEIGHT_ZERO_VP;
    QuickLauncherCoordinator.lastHeightVp = -1;
    QuickLauncherCoordinator.lastDensity = -1;
    QuickLauncherCoordinator.heightOpSeq += 1;
    QuickLauncherCoordinator.mainHiddenInTray = false;
    const quickCtx = QuickLauncherCoordinator.quickContext;
    QuickLauncherCoordinator.cancelPendingBlurCheck();
    QuickLauncherCoordinator.quickContext = null;
    QuickLauncherCoordinator.quickWindow = null;
    QuickLauncherCoordinator.quickVisible = false;
    QuickLauncherCoordinator.quickWindowActive = false;
    if (quickCtx) {
      try {
        await quickCtx.terminateSelf();
      } catch (_err) {
        // ignore
      }
    }
    QuickLauncherCoordinator.initialized = false;
  }

  static cleanup(): void {
    QuickLauncherCoordinator.cleanupAsync();
  }
}
