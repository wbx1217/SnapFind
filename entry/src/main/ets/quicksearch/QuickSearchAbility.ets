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
    windowStage.loadContent('pages/QuickSearch', (err) => {
      if (err.code) {
        hilog.error(LOG_DOMAIN, TAG, 'loadContent QuickSearch failed: %{public}s', JSON.stringify(err));
        return;
      }
      this.configureWindow(windowStage);
    });
  }

  private configureWindow(windowStage: window.WindowStage): void {
    try {
      const win = windowStage.getMainWindowSync();
      this.mainWin = win;
      QuickLauncherCoordinator.bindQuickWindow(this.context, win);

      try {
        win.setWindowDecorVisible(false);
      } catch (err) {
        const e = err as BusinessError;
        hilog.warn(LOG_DOMAIN, TAG, 'setWindowDecorVisible failed: %{public}d', e.code);
      }

      // 参照 Spotlight / Raycast 范式隐藏全部系统三键（通过 Esc / 失焦 / 热键收起，避免与输入框清空按钮冲突）
      try {
        win.setWindowTitleButtonVisible(false, false, false);
      } catch (err) {
        const e = err as BusinessError;
        hilog.warn(LOG_DOMAIN, TAG, 'setWindowTitleButtonVisible failed: %{public}d', e.code);
      }

      try {
        win.setWindowBackgroundColor('#00000000');
      } catch (err) {
        const e = err as BusinessError;
        hilog.warn(LOG_DOMAIN, TAG, 'setWindowBackgroundColor failed: %{public}d', e.code);
      }

      win.setWindowCornerRadius(16).catch((err: BusinessError) => {
        hilog.warn(LOG_DOMAIN, TAG, 'setWindowCornerRadius failed: %{public}d', err.code);
      });

      win.setWindowTopmost(true).catch((err: BusinessError) => {
        hilog.warn(LOG_DOMAIN, TAG, 'setWindowTopmost failed: code=%{public}d', err.code);
      });

      // 通过 isForcible=true（px 单位，API 15+）突破 2in1 自由窗默认最小高度，解锁至 56vp 单行搜索条。
      this.applyWindowLimits(true);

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

      // 首次冷启动时 WINDOW_ACTIVE 可能早于 loadContent 回调派发，主动同步一次激活态，
      // 防止 quickVisible 滞留 false 导致首次点击外部失焦无法收起。
      QuickLauncherCoordinator.notifyQuickActivated();
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, TAG, 'configureWindow failed: code=%{public}d', e.code);
    }
  }

  /**
   * 按窗口当前所在显示器计算宽高限制，并在限制生效后套用**当前期望高度**（而非硬编码 56vp）再居中。
   * 这样用户快速输入已展开到目标高度后，不会被 setWindowLimits 的异步回调压回单行。
   */
  private applyWindowLimits(recenter: boolean): void {
    const win = this.mainWin;
    if (!win) {
      return;
    }
    const applyCurrentGeometry = (): void => {
      QuickLauncherCoordinator.resizeQuickWindow(
        QuickLauncherCoordinator.getDesiredQuickHeightVp(),
        recenter
      );
    };
    try {
      const disp: display.Display | null = QuickLauncherCoordinator.resolveDisplayForWindow(win);
      const density = disp !== null && disp.densityPixels > 0 ? disp.densityPixels : 2;
      const displayHeightVp = disp !== null ? QuickLauncherCoordinator.getDisplayHeightVp(disp) : 900;
      const widthPx = Math.round(QUICK_WINDOW_WIDTH_VP * density);
      const minHeightPx = Math.round(QUICK_HEIGHT_ZERO_VP * density);
      const maxHeightVp = computeQuickMaxHeightVp(displayHeightVp);
      const maxHeightPx = Math.round(maxHeightVp * density);
      win.setWindowLimits({
        minWidth: widthPx,
        maxWidth: widthPx,
        minHeight: minHeightPx,
        maxHeight: maxHeightPx
      }, true).then(() => {
        applyCurrentGeometry();
      }).catch((err: BusinessError) => {
        hilog.warn(LOG_DOMAIN, TAG, 'setWindowLimits failed: code=%{public}d', err.code);
        applyCurrentGeometry();
      });
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(LOG_DOMAIN, TAG, 'setWindowLimits threw: code=%{public}d', e.code);
      applyCurrentGeometry();
    }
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
