import { common } from '@kit.AbilityKit';
import { ResultList } from '../components/ResultList';
import { SearchFilterBar } from '../components/SearchFilterBar';
import { SearchViewModel } from '../viewmodel/SearchViewModel';

@Entry
@Component
struct Index {
  @State vm: SearchViewModel = new SearchViewModel();
  private firstShow: boolean = true;

  aboutToAppear(): void {
    this.vm.initialize(this.getUIContext().getHostContext() as common.UIAbilityContext);
  }

  /** 从目录树页返回时重新读取勾选结果；首次进入由 initialize 负责，避免重复扫描。 */
  onPageShow(): void {
    if (this.firstShow) {
      this.firstShow = false;
      return;
    }
    this.vm.refreshSelection();
  }

  aboutToDisappear(): void {
    this.vm.destroy();
  }

  /** 直接进目录页；未授权时先拉起 Picker，授权不成功就不跳转。 */
  private async openDirectory(): Promise<void> {
    const ok: boolean = await this.vm.ensureAuthorized();
    if (ok) {
      this.getUIContext().getRouter().pushUrl({ url: 'pages/DirectoryTreePage' });
    }
  }

  build() {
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
}
