import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { HdsNavigation } from '@kit.UIDesignKit';
import { LOG_DOMAIN, LOG_TAG } from '../common/constants/AppConfig';
import { ROUTE_DIRECTORY_TREE } from '../common/constants/Routes';
import { EmptyNavParam } from '../common/model/NavParams';
import { ResultList } from '../components/ResultList';
import { SearchFilterBar } from '../components/SearchFilterBar';
import { SearchViewModel } from '../viewmodel/SearchViewModel';

/**
 * 首页：HdsNavigation 作为整个应用的导航根容器（起始版本 5.1.0(18)）。
 *
 * 标题栏仍由页面自绘，所以 hideTitleBar(true)；换成系统标题栏时可直接删掉这一行，
 * 把「重新扫描」「目录」搬进 titleBar 的 menu。
 */
@Entry
@ComponentV2
struct Index {
  @Local vm: SearchViewModel = new SearchViewModel();
  /** 路由栈：根容器与子页面必须共享同一实例，子页面用 @Consumer 取。 */
  @Provider('pageInfos') pageStack: NavPathStack = new NavPathStack();
  /**
   * 目录页「保存并返回」后通知首页重新读配置。
   *
   * 不用 pushPathByName 的 onPop：实测在 HdsNavigation 下出栈时不回调，
   * 首页拿不到刷新时机；显式回调的时序也更可控（保存成功才通知）。
   */
  @Provider('onDirectorySaved') onDirectorySaved: () => void = (): void => {
    this.vm.refreshSelection();
  };

  aboutToAppear(): void {
    this.vm.initialize(this.getUIContext().getHostContext() as common.UIAbilityContext);
  }

  aboutToDisappear(): void {
    this.vm.destroy();
  }

  /**
   * 直接进目录页；未授权时先拉起 Picker，授权不成功就不跳转。
   *
   * 刷新时机由 onDirectorySaved 回调负责，不依赖出栈事件。
   */
  private async openDirectory(): Promise<void> {
    try {
      const ok: boolean = await this.vm.ensureAuthorized();
      if (!ok) {
        return;
      }
      this.pageStack.pushPathByName(ROUTE_DIRECTORY_TREE, new EmptyNavParam());
      hilog.info(LOG_DOMAIN, LOG_TAG, `directory opened, stack=${this.pageStack.size()}`);
    } catch (err) {
      // 路由名未注册或页面构建失败都会抛在这里，必须留痕，否则表现为「点了没反应」。
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `openDirectory failed: ${e.code} ${e.message}`);
    }
  }

  build() {
    HdsNavigation(this.pageStack) {
      Column() {
        Row() {
          Text('文件搜索')
            .fontSize(20)
            .fontWeight(FontWeight.Bold)
          Blank()
          Text(this.vm.authorized
            ? (this.vm.scanning ? `索引中 ${this.vm.indexedCount}` : `已索引 ${this.vm.indexedCount}`)
            : '未授权目录')
            .fontSize(13)
            .fontColor('#6B7785')
          Button('重新扫描')
            .fontSize(12)
            .height(28)
            .padding({ left: 10, right: 10 })
            .backgroundColor('#F1F3F5')
            .fontColor('#1F2933')
            .margin({ left: 12 })
            .onClick(() => {
              this.vm.rescan();
            })
          Button('目录')
            .id('openDirectoryButton')
            .fontSize(12)
            .height(28)
            .padding({ left: 10, right: 10 })
            .margin({ left: 8 })
            .onClick(() => {
              this.openDirectory();
            })
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 16, bottom: 12 })

        Search({
          value: this.vm.query,
          placeholder: '搜索文件名，空格分隔多个关键词'
        })
          .width('calc(100% - 40vp)')
          .margin({ bottom: 10 })
          .onChange((value: string) => {
            this.vm.onQueryChanged(value);
          })

        SearchFilterBar({ vm: this.vm })

        Text(`找到 ${this.vm.resultCount} 个结果`)
          .fontSize(12)
          .fontColor('#8A9099')
          .width('100%')
          .padding({ left: 20, bottom: 6 })

        ResultList({ vm: this.vm })
      }
      .width('100%')
      .height('100%')
      .backgroundColor('#FFFFFF')
    }
    // 2in1 宽屏下默认 Auto 会走分栏，把首页压进 240vp 的 navBar，按钮会被裁掉。
    // 目录页自身已是左右分栏，再套一层分栏只会更挤，所以固定单栏栈。
    .mode(NavigationMode.Stack)
    .hideTitleBar(true)
  }
}
