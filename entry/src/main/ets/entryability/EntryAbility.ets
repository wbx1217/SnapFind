import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { display, window } from '@kit.ArkUI';
import { LOG_DOMAIN } from '../common/constants/AppConfig';
import { SearchRepository } from '../data/repository/SearchRepository';
import { QuickLauncherCoordinator } from '../data/service/QuickLauncherCoordinator';

const TAG = 'EntryAbility';
const DEFAULT_MAIN_WIDTH_VP: number = 1120;
const DEFAULT_MAIN_HEIGHT_VP: number = 720;

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
  }

  onDestroy(): void {
    QuickLauncherCoordinator.cleanup();
    SearchRepository.flushSnapshot();
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(LOG_DOMAIN, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
        return;
      }
    });

    // 2in1 窗口顶栏保留系统原生「应用图标 + 闪搜」标识，下方工具栏不再重复展示应用名。
    try {
      const mainWin = windowStage.getMainWindowSync();
      mainWin.setWindowTitle('闪搜');
      this.applyCompactCenteredGeometry(mainWin);
      QuickLauncherCoordinator.init(this.context, mainWin);
      mainWin.on('windowWillClose', async (): Promise<boolean> => {
        // P1-13/P2-17：仅当「关闭主窗隐藏到托盘」开启且托盘真实就绪时才隐藏；
        // 托盘图标解码失败/注册超时/报错时绝不允许把主窗隐藏成“无入口”的不可见进程，改为正常关闭。
        if (QuickLauncherCoordinator.canHideMainToTray()) {
          const hidden: boolean = QuickLauncherCoordinator.hideMainToTray();
          if (hidden) {
            return true;
          }
        }
        hilog.warn(LOG_DOMAIN, TAG,
          'main window closes normally: closeToTray=%{public}s trayReady=%{public}s',
          QuickLauncherCoordinator.isCloseToTrayEnabled() ? 'true' : 'false',
          QuickLauncherCoordinator.isTrayReady() ? 'true' : 'false');
        await QuickLauncherCoordinator.cleanupAsync();
        return false;
      });
    } catch (err) {
      hilog.error(LOG_DOMAIN, TAG, 'mainWindow setup failed: %{public}s', JSON.stringify(err));
    }

    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (err) {
      hilog.error(LOG_DOMAIN, TAG, 'setColorMode failed: %{public}s', JSON.stringify(err));
    }
  }

  /** 以紧凑和谐的 1120×720vp 尺寸启动并居中于当前显示器（小屏自动按可用区夹紧）。 */
  private applyCompactCenteredGeometry(mainWin: window.Window): void {
    try {
      const disp: display.Display | null = QuickLauncherCoordinator.resolveDisplayForWindow(mainWin);
      if (disp === null) {
        return;
      }
      const density: number = disp.densityPixels > 0 ? disp.densityPixels : 2;
      const availW: number = disp.availableWidth > 0 ? disp.availableWidth : disp.width;
      const availH: number = disp.availableHeight > 0 ? disp.availableHeight : disp.height;
      const targetW: number = Math.min(Math.round(DEFAULT_MAIN_WIDTH_VP * density), Math.round(availW * 0.92));
      const targetH: number = Math.min(Math.round(DEFAULT_MAIN_HEIGHT_VP * density), Math.round(availH * 0.88));
      const leftPx: number = Math.max(0, Math.round((disp.width - targetW) / 2));
      const topPx: number = Math.max(0, Math.round((availH - targetH) / 2));
      mainWin.resize(targetW, targetH).then(() => {
        mainWin.moveWindowTo(leftPx, topPx).catch(() => {});
      }).catch(() => {});
    } catch (_err) {
      // ignore geometry fallback
    }
  }

  onWindowStageDestroy(): void {
  }

  onForeground(): void {
    QuickLauncherCoordinator.cancelIdleTrim();
  }

  onBackground(): void {
    // 退到后台时把索引落盘并预约闲置 mmap 页回收。
    SearchRepository.flushSnapshot();
    QuickLauncherCoordinator.scheduleIdleTrim();
  }
}
