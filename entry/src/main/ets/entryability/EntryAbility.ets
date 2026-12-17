import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { LOG_DOMAIN } from '../common/constants/AppConfig';
import { SearchRepository } from '../data/repository/SearchRepository';
import { QuickLauncherCoordinator } from '../data/service/QuickLauncherCoordinator';

const TAG = 'EntryAbility';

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
      QuickLauncherCoordinator.init(this.context, mainWin);
      mainWin.on('windowWillClose', async (): Promise<boolean> => {
        if (!QuickLauncherCoordinator.isCloseToTrayEnabled()) {
          return false;
        }
        QuickLauncherCoordinator.hideMainToTray();
        return true;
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
