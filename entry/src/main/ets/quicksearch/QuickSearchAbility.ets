import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { display, window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN } from '../common/constants/AppConfig';
import {
  QUICK_HEIGHT_ZERO_VP,
  QUICK_WINDOW_WIDTH_VP,
  computeQuickMaxHeightVp
} from '../domain/QuickSessionState';
import { QuickLauncherCoordinator } from '../data/service/QuickLauncherCoordinator';

const TAG: string = 'QuickSearchAbility';

/**
 * 独立无边框置顶快速搜索窗口（仅需 normal 级 WINDOW_TOPMOST，零 ACL）。
 *
 * 零闪烁核心：拦截 windowWillClose 改走 hideAbility()，永不销毁重建，
 * 避免再次唤起时系统弹出默认大尺寸启动页。
 */
export default class QuickSearchAbility extends UIAbility {
  private mainWin: window.Window | null = null;
  private windowEventBound: boolean = false;
  private windowCloseBound: boolean = false;
  private displayChangeBound: boolean = false;

  /** 窗口跨屏移动时按新显示器重算限制并重新居中（活跃显示器跟随，而非固定默认屏）。 */
  private readonly displayChangeListener: (displayId: number) => void = (_displayId: number): void => {
    hilog.info(LOG_DOMAIN, TAG, 'window displayIdChange: %{public}d', _displayId);
    this.applyWindowLimits(true);
  };

  onCreate(_want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(LOG_DOMAIN, TAG, 'QuickSearchAbility onCreate');
  }

  onNewWant(_want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    if (this.mainWin) {
      this.mainWin.showWindow().then(() => {
        QuickLauncherCoordinator.notifyQuickActivated();
      }).catch((err: BusinessError) => {
        hilog.warn(LOG_DOMAIN, TAG, 'onNewWant showWindow failed: %{public}d', err.code);
      });
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    this.prepareWindowAndLoad(windowStage);
  }

  /**
   * 关键顺序（HarmonyOS 2in1 WindowManager 实测约束）：
   * - `loadContent` 之前：先绑定监听 + 强制 `setWindowLimits(72vp, true)` + `resize`，保持首帧高度与零态一致；
   * - `loadContent` 回调之后：此时 `UIContent` 与默认装饰栏已挂载，必须在这里调用 `setWindowDecorVisible(false)`
   *   和 `setWindowTitleButtonVisible(false, false, false)`，否则装饰栏会被 `loadContent` 重置回来！
   */
  private async prepareWindowAndLoad(windowStage: window.WindowStage): Promise<void> {
    let win: window.Window | null = null;
    try {
      win = windowStage.getMainWindowSync();
      this.mainWin = win;
      QuickLauncherCoordinator.bindQuickWindow(this.context, win);

      if (!this.displayChangeBound) {
        try {
          win.on('displayIdChange', this.displayChangeListener);
          this.displayChangeBound = true;
        } catch (err) {
          const e = err as BusinessError;
          hilog.warn(LOG_DOMAIN, TAG, 'on displayIdChange failed: %{public}d', e.code);
        }
      }

      if (!this.windowCloseBound) {
        win.on('windowWillClose', async (): Promise<boolean> => {
          QuickLauncherCoordinator.hideQuickSearch('escape');
          return true;
        });
        this.windowCloseBound = true;
      }

      if (!this.windowEventBound) {
        win.on('windowEvent', (eventType: window.WindowEventType) => {
          if (eventType === window.WindowEventType.WINDOW_ACTIVE) {
            QuickLauncherCoordinator.notifyQuickActivated();
          } else if (eventType === window.WindowEventType.WINDOW_INACTIVE) {
            QuickLauncherCoordinator.notifyQuickBlurred();
          }
        });
        this.windowEventBound = true;
      }

      // 通过 isForcible=true（px 单位，API 15+）锁定 2in1 自由窗最小高度至 72vp，与冷启动初始高度完全对齐。
      await this.applyWindowLimitsAsync(true);
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, TAG, 'prepareWindowAndLoad pre-config failed: code=%{public}d', e.code);
    }

    windowStage.loadContent('pages/QuickSearch', (err) => {
      if (err.code) {
        hilog.error(LOG_DOMAIN, TAG, 'loadContent QuickSearch failed: %{public}s', JSON.stringify(err));
        return;
      }
      const targetWin = win ?? this.mainWin;
      if (targetWin) {
        try {
          targetWin.setWindowDecorVisible(false);
        } catch (e1) {
          const b1 = e1 as BusinessError;
          hilog.warn(LOG_DOMAIN, TAG, 'setWindowDecorVisible failed: %{public}d', b1.code);
        }
        try {
          targetWin.setWindowTitleButtonVisible(false, false, false);
        } catch (e2) {
          const b2 = e2 as BusinessError;
          hilog.warn(LOG_DOMAIN, TAG, 'setWindowTitleButtonVisible failed: %{public}d', b2.code);
        }
        targetWin.setWindowCornerRadius(16).catch((e3: BusinessError) => {
          hilog.warn(LOG_DOMAIN, TAG, 'setWindowCornerRadius failed: %{public}d', e3.code);
        });
        targetWin.setWindowTopmost(true).catch((e4: BusinessError) => {
          hilog.warn(LOG_DOMAIN, TAG, 'setWindowTopmost failed: code=%{public}d', e4.code);
        });
      }
      // 首次冷启动时 WINDOW_ACTIVE 可能早于 loadContent 回调派发，主动同步一次激活态，
      // 防止 quickVisible 滞留 false 导致首次点击外部失焦无法收起。
      QuickLauncherCoordinator.notifyQuickActivated();
    });
  }

  /**
   * 按窗口当前所在显示器计算宽高限制，并在限制生效后套用**当前期望高度**（而非硬编码 72vp）再居中。
   * 这样用户快速输入已展开到目标高度后，不会被 setWindowLimits 的异步回调压回单行。
   */
  private applyWindowLimits(recenter: boolean): void {
    this.applyWindowLimitsAsync(recenter);
  }

  private async applyWindowLimitsAsync(recenter: boolean): Promise<void> {
    const win = this.mainWin;
    if (!win) {
      return;
    }
    try {
      const disp: display.Display | null = QuickLauncherCoordinator.resolveDisplayForWindow(win);
      const density = disp !== null && disp.densityPixels > 0 ? disp.densityPixels : 2;
      const displayHeightVp = disp !== null ? QuickLauncherCoordinator.getDisplayHeightVp(disp) : 900;
      const widthPx = Math.round(QUICK_WINDOW_WIDTH_VP * density);
      const minHeightPx = Math.round(QUICK_HEIGHT_ZERO_VP * density);
      const maxHeightVp = computeQuickMaxHeightVp(displayHeightVp);
      const maxHeightPx = Math.round(maxHeightVp * density);
      await win.setWindowLimits({
        minWidth: widthPx,
        maxWidth: widthPx,
        minHeight: minHeightPx,
        maxHeight: maxHeightPx
      }, true);
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(LOG_DOMAIN, TAG, 'setWindowLimits failed: code=%{public}d', e.code);
    }
    await QuickLauncherCoordinator.resizeQuickWindow(
      QuickLauncherCoordinator.getDesiredQuickHeightVp(),
      recenter
    );
  }

  onWindowStageDestroy(): void {
    if (this.mainWin) {
      if (this.windowEventBound) {
        try {
          this.mainWin.off('windowEvent');
        } catch (_err) {
          // ignore
        }
        this.windowEventBound = false;
      }
      if (this.windowCloseBound) {
        try {
          this.mainWin.off('windowWillClose');
        } catch (_err) {
          // ignore
        }
        this.windowCloseBound = false;
      }
      if (this.displayChangeBound) {
        try {
          this.mainWin.off('displayIdChange', this.displayChangeListener);
        } catch (_err) {
          // ignore
        }
        this.displayChangeBound = false;
      }
      this.mainWin = null;
    }
    QuickLauncherCoordinator.bindQuickWindow(null, null);
  }
}
