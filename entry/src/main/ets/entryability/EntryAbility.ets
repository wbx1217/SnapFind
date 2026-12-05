import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { SearchRepository } from '../data/repository/SearchRepository';

const DOMAIN = 0x4F53;
const TAG = 'EntryAbility';

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
  }

  onDestroy(): void {
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
        return;
      }
    });

    // 2in1 的窗口标题栏会再画一遍应用名，与 HDS 标题栏重复成一个“文件搜索 文件搜索”。
    // 应用身份由窗口图标 + 任务栏保证，标题栏里只留 HDS 那一行，清空 caption 文字。
    try {
      windowStage.getMainWindowSync().setWindowTitle('');
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'setWindowTitle failed: %{public}s', JSON.stringify(err));
    }

    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'setColorMode failed: %{public}s', JSON.stringify(err));
    }
  }

  onWindowStageDestroy(): void {
  }

  onForeground(): void {
  }

  onBackground(): void {
    // 退到后台时把索引落盘：这是「下次冷启动秒开」最关键的一次保存。
    // 扫描完成时也会存，但用户可能在扫描没跑完时就切走。
    try {
      SearchRepository.flushSnapshot();
    } catch (err) {
      // 存不下来不影响任何功能，只是下次启动慢一点。
      hilog.warn(DOMAIN, TAG, 'flushSnapshot skipped');
    }
  }
}
