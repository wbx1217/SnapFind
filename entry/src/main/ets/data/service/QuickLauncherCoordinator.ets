import { common, StartOptions, Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { display, promptAction, window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN } from '../../common/constants/AppConfig';
import { HotkeySpec } from '../../domain/QuickLauncherPolicy';
import {
  DismissReason,
  HandoffPayload,
  QUICK_HEIGHT_ZERO_VP,
  QUICK_WINDOW_WIDTH_VP,
  QuickSessionState,
  ReinvokeDecision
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
 * - 提供主窗交接（Handoff）与托盘重新扫描的事件路由。
 */
export class QuickLauncherCoordinator {
  private static initialized: boolean = false;
  private static mainContext: common.UIAbilityContext | null = null;
  private static mainWindow: window.Window | null = null;
  private static quickContext: common.UIAbilityContext | null = null;
  private static quickWindow: window.Window | null = null;
  private static quickVisible: boolean = false;
  private static mainHiddenInTray: boolean = false;
  private static closeToTray: boolean = true;
  private static trayHintShown: boolean = false;
  private static customHotkey: HotkeySpec | null = null;
  private static lastHeightVp: number = QUICK_HEIGHT_ZERO_VP;

  private static prefsStore: LauncherPrefsStore | null = null;
  private static hotkeyService: GlobalHotkeyService = new GlobalHotkeyService();
  private static trayService: StatusBarTrayService = new StatusBarTrayService();
  private static sessionState: QuickSessionState = new QuickSessionState();

  private static onQuickActivatedCb: ((decision: ReinvokeDecision) => void) | null = null;
  private static hasQuickInputCb: (() => boolean) | null = null;
  private static onHandoffCb: ((payload: HandoffPayload) => void) | null = null;
  private static onRescanCb: (() => void) | null = null;
  private static onPrefsChangedCb: (() => void) | null = null;
  private static pendingHandoff: HandoffPayload | null = null;
  private static idleTrimTimer: number = -1;

  /** 退后台/隐藏至托盘后延迟 15 秒释放只读 mmap 干净页，兼顾低常驻内存与短时切回零换页。 */
  static scheduleIdleTrim(): void {
    QuickLauncherCoordinator.cancelIdleTrim();
    QuickLauncherCoordinator.idleTrimTimer = setTimeout(() => {
      QuickLauncherCoordinator.idleTrimTimer = -1;
      if (!QuickLauncherCoordinator.quickVisible) {
        SearchRepository.trimMemory();
      }
    }, 15_000);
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

    await QuickLauncherCoordinator.trayService.init(
      context,
      QuickLauncherCoordinator.hotkeyService.getActiveLabel(),
      {
        onOpenMain: () => QuickLauncherCoordinator.openMainWindow(),
        onQuickSearch: () => QuickLauncherCoordinator.showQuickSearch(),
        onRescan: () => QuickLauncherCoordinator.triggerRescan()
      }
    );

    if (QuickLauncherCoordinator.onPrefsChangedCb) {
      QuickLauncherCoordinator.onPrefsChangedCb();
    }
  }

  static isCloseToTrayEnabled(): boolean {
    return QuickLauncherCoordinator.closeToTray;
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

  static isUsingCustomHotkey(): boolean {
    return QuickLauncherCoordinator.customHotkey !== null;
  }

  static async setCloseToTray(enabled: boolean): Promise<void> {
    QuickLauncherCoordinator.closeToTray = enabled;
    if (QuickLauncherCoordinator.prefsStore) {
      await QuickLauncherCoordinator.prefsStore.saveCloseToTray(enabled);
    }
    if (QuickLauncherCoordinator.onPrefsChangedCb) {
      QuickLauncherCoordinator.onPrefsChangedCb();
    }
  }

  static async updateCustomHotkey(spec: HotkeySpec): Promise<HotkeyBindResult> {
    const res = await QuickLauncherCoordinator.hotkeyService.rebind(spec);
    if (res.ok && res.activeSpec) {
      QuickLauncherCoordinator.customHotkey = res.activeSpec;
      if (QuickLauncherCoordinator.prefsStore) {
        await QuickLauncherCoordinator.prefsStore.saveCustomHotkey(res.activeSpec);
      }
      QuickLauncherCoordinator.trayService.updateHotkeyLabel(res.activeSpec.label);
      if (QuickLauncherCoordinator.onPrefsChangedCb) {
        QuickLauncherCoordinator.onPrefsChangedCb();
      }
    }
    return res;
  }

  static async resetDefaultHotkey(): Promise<HotkeyBindResult> {
    QuickLauncherCoordinator.hotkeyService.unregister();
    QuickLauncherCoordinator.customHotkey = null;
    if (QuickLauncherCoordinator.prefsStore) {
      await QuickLauncherCoordinator.prefsStore.saveCustomHotkey(null);
    }
    const res = await QuickLauncherCoordinator.hotkeyService.registerBest(null, () => {
      QuickLauncherCoordinator.toggleQuickSearch();
    });
    QuickLauncherCoordinator.trayService.updateHotkeyLabel(QuickLauncherCoordinator.hotkeyService.getActiveLabel());
    if (QuickLauncherCoordinator.onPrefsChangedCb) {
      QuickLauncherCoordinator.onPrefsChangedCb();
    }
    return res;
  }

  static setQuickCallbacks(
    onActivated: ((decision: ReinvokeDecision) => void) | null,
    hasInput: (() => boolean) | null
  ): void {
    QuickLauncherCoordinator.onQuickActivatedCb = onActivated;
    QuickLauncherCoordinator.hasQuickInputCb = hasInput;
  }

  static setMainCallbacks(
    onHandoff: ((payload: HandoffPayload) => void) | null,
    onRescan: (() => void) | null,
    onPrefsChanged: (() => void) | null
  ): void {
    QuickLauncherCoordinator.onHandoffCb = onHandoff;
    QuickLauncherCoordinator.onRescanCb = onRescan;
    QuickLauncherCoordinator.onPrefsChangedCb = onPrefsChanged;
    if (onHandoff && QuickLauncherCoordinator.pendingHandoff) {
      const p = QuickLauncherCoordinator.pendingHandoff;
      QuickLauncherCoordinator.pendingHandoff = null;
      onHandoff(p);
    }
  }

  static bindQuickWindow(context: common.UIAbilityContext | null, win: window.Window | null): void {
    QuickLauncherCoordinator.quickContext = context;
    QuickLauncherCoordinator.quickWindow = win;
    QuickLauncherCoordinator.quickVisible = false;
    QuickLauncherCoordinator.lastHeightVp = QUICK_HEIGHT_ZERO_VP;
    QuickLauncherCoordinator.sessionState.resetHolds();
  }

  static holdDismiss(): void {
    QuickLauncherCoordinator.sessionState.holdDismiss();
  }

  static releaseDismiss(): void {
    QuickLauncherCoordinator.sessionState.releaseDismiss();
  }

  static shouldDismissOnBlur(): boolean {
    return QuickLauncherCoordinator.sessionState.shouldDismissOnBlur();
  }

  static notifyQuickActivated(): void {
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

  static pauseHotkeyForRecording(): void {
    QuickLauncherCoordinator.hotkeyService.unregister();
  }

  static async resumeHotkeyAfterRecording(): Promise<void> {
    if (QuickLauncherCoordinator.hotkeyService.getActiveSpec() !== null) {
      return;
    }
    await QuickLauncherCoordinator.hotkeyService.registerBest(
      QuickLauncherCoordinator.customHotkey,
      () => QuickLauncherCoordinator.toggleQuickSearch()
    );
    QuickLauncherCoordinator.trayService.updateHotkeyLabel(QuickLauncherCoordinator.hotkeyService.getActiveLabel());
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
      const disp = display.getDefaultDisplaySync();
      const density = disp.densityPixels > 0 ? disp.densityPixels : 2;
      const widthPx = Math.round(QUICK_WINDOW_WIDTH_VP * density);
      const heightPx = Math.round(QUICK_HEIGHT_ZERO_VP * density);
      options.windowWidth = widthPx;
      options.windowHeight = heightPx;
      options.windowLeft = Math.max(0, Math.round((disp.width - widthPx) / 2));
      options.windowTop = Math.max(48, Math.round(disp.height * 0.2));
      options.minWindowWidth = QUICK_WINDOW_WIDTH_VP;
      options.maxWindowWidth = QUICK_WINDOW_WIDTH_VP;
      options.minWindowHeight = QUICK_HEIGHT_ZERO_VP;
    } catch (_err) {
      // ignore display query failure, QuickSearchAbility will resize as fallback
    }
    ctx.startAbility(want, options).catch((err: BusinessError) => {
      hilog.error(LOG_DOMAIN, TAG, 'startAbility(QuickSearchAbility) failed: code=%{public}d', err.code);
    });
  }

  static hideQuickSearch(reason: DismissReason): void {
    if (!QuickLauncherCoordinator.quickVisible && reason === 'light_dismiss') {
      return;
    }
    QuickLauncherCoordinator.quickVisible = false;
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

  /** 根据视觉阶段与结果条数同步缩放浮窗高度（保持宽度与顶部坐标不变，避免零态遮挡桌面点击）。 */
  static resizeQuickWindow(heightVp: number, forceCenter: boolean = false): void {
    const win = QuickLauncherCoordinator.quickWindow;
    if (!win) {
      return;
    }
    const clampedVp = Math.max(QUICK_HEIGHT_ZERO_VP, Math.round(heightVp));
    if (!forceCenter && clampedVp === QuickLauncherCoordinator.lastHeightVp) {
      return;
    }
    QuickLauncherCoordinator.lastHeightVp = clampedVp;
    try {
      const disp = display.getDefaultDisplaySync();
      const density = disp.densityPixels > 0 ? disp.densityPixels : 2;
      const widthPx = Math.round(QUICK_WINDOW_WIDTH_VP * density);
      const heightPx = Math.round(clampedVp * density);
      win.resize(widthPx, heightPx).then(() => {
        if (forceCenter) {
          const leftPx = Math.max(0, Math.round((disp.width - widthPx) / 2));
          const topPx = Math.max(48, Math.round(disp.height * 0.2));
          win.moveWindowTo(leftPx, topPx).catch(() => {});
        }
      }).catch((err: BusinessError) => {
        hilog.warn(LOG_DOMAIN, TAG, 'resizeQuickWindow failed: code=%{public}d', err.code);
      });
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(LOG_DOMAIN, TAG, 'getDefaultDisplaySync failed: %{public}d', e.code);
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

  static hideMainToTray(): void {
    QuickLauncherCoordinator.mainHiddenInTray = true;
    QuickLauncherCoordinator.scheduleIdleTrim();
    if (!QuickLauncherCoordinator.trayHintShown) {
      QuickLauncherCoordinator.trayHintShown = true;
      if (QuickLauncherCoordinator.prefsStore) {
        QuickLauncherCoordinator.prefsStore.saveTrayHintShown(true);
      }
      if (QuickLauncherCoordinator.mainWindow) {
        try {
          const hotkey = QuickLauncherCoordinator.hotkeyService.getActiveLabel();
          const hint = hotkey.length > 0 && hotkey !== '未启用'
            ? `已收至右上角托盘，按 ${hotkey} 可随时快搜`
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
      return;
    }
    if (QuickLauncherCoordinator.mainWindow) {
      QuickLauncherCoordinator.mainWindow.minimize().catch(() => {});
    }
  }

  private static triggerRescan(): void {
    if (QuickLauncherCoordinator.onRescanCb) {
      QuickLauncherCoordinator.onRescanCb();
    }
  }

  static cleanup(): void {
    QuickLauncherCoordinator.cancelIdleTrim();
    QuickLauncherCoordinator.hotkeyService.destroy();
    QuickLauncherCoordinator.trayService.destroy();
    QuickLauncherCoordinator.sessionState.resetHolds();
    QuickLauncherCoordinator.initialized = false;
  }
}
