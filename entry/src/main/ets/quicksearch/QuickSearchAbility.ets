import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN } from '../common/constants/AppConfig';
import { QUICK_HEIGHT_ZERO_VP } from '../domain/QuickSessionState';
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

      QuickLauncherCoordinator.resizeQuickWindow(QUICK_HEIGHT_ZERO_VP, true);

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
            if (QuickLauncherCoordinator.shouldDismissOnBlur()) {
              QuickLauncherCoordinator.hideQuickSearch('light_dismiss');
            }
          }
        });
        this.windowEventBound = true;
      }
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, TAG, 'configureWindow failed: code=%{public}d', e.code);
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
      this.mainWin = null;
    }
    QuickLauncherCoordinator.bindQuickWindow(null, null);
  }
}
