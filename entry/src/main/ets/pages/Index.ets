import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { HdsNavigation } from '@kit.UIDesignKit';
import { LOG_DOMAIN, LOG_TAG } from '../common/constants/AppConfig';
import { ROUTE_DIRECTORY_TREE } from '../common/constants/Routes';
import { DirectoryNavParam } from '../common/model/NavParams';
import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { AuthGuideModal } from '../components/AuthGuideModal';
import { PreviewPane } from '../components/PreviewPane';
import { ResultList } from '../components/ResultList';
import { SearchFilterBar } from '../components/SearchFilterBar';
import { SearchSidebar } from '../components/SearchSidebar';
import { SearchViewModel } from '../viewmodel/SearchViewModel';

/** 响应式断点（鸿蒙 2in1 宽窗最佳实践）：窄窗自动收起副栏、全屏宽窗适度加宽栏宽与搜索框。 */
const BP_COMPACT: number = 820;
const BP_WIDE: number = 1280;

/**
 * 鸿蒙 PC 2in1 主工作台（无底部状态栏，信息全收敛至顶栏与表头 Tag）：
 * - 顶栏左：侧边栏开关 + 「文件搜索」标题 + 「已索引 N 项」微胶囊 Tag（扫描/校准中带原生小太阳旋转指示器）；
 * - 顶栏中：居中自适应宽度 HDS 胶囊搜索框；
 * - 顶栏右：「重新扫描（弹跳动效）」+「预览开关」+「目录管理」；
 * - 主体三栏：毛玻璃侧边栏 + 中间后缀过滤与高密度文件表 + 右侧分级质感预览卡（均带响应式宽度与切换动效）。
 */
@Entry
@ComponentV2
struct Index {
  @Local vm: SearchViewModel = new SearchViewModel();
  @Provider('pageInfos') pageStack: NavPathStack = new NavPathStack();
  @Local windowWidth: number = 1080;
  @Local rescanBounce: number = 0;
  @Local showAuthGuide: boolean = false;
  @Local authCancelledOnce: boolean = false;
  @Local authorizing: boolean = false;
  private listScroller: Scroller = new Scroller();
  private userToggledPanes: boolean = false;

  @Provider('onDirectorySaved') onDirectorySaved: () => void = (): void => {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'onDirectorySaved callback triggered');
    this.vm.refreshSelection();
    try {
      this.getUIContext().getPromptAction().showToast({
        message: '目录范围已保存',
        duration: 1800,
      });
    } catch (_err) {
      // ignore
    }
  };

  aboutToAppear(): void {
    this.initApp();
  }

  aboutToDisappear(): void {
    this.vm.destroy();
  }

  private async initApp(): Promise<void> {
    const started: number = Date.now();
    hilog.info(LOG_DOMAIN, LOG_TAG, 'Index initApp start');
    await this.vm.initialize(
      this.getUIContext().getHostContext() as common.UIAbilityContext
    );
    if (!this.vm.authorized) {
      this.showAuthGuide = true;
    }
    hilog.info(LOG_DOMAIN, LOG_TAG,
      `Index initApp done in ${Date.now() - started}ms, authorized=${this.vm.authorized}`);
  }

  private async handleConfirmAuth(): Promise<void> {
    if (this.authorizing) {
      return;
    }
    this.authorizing = true;
    hilog.info(LOG_DOMAIN, LOG_TAG, 'AuthGuideModal confirmed, opening system picker');
    const ok: boolean = await this.vm.authorizeRoot();
    this.authorizing = false;
    if (ok) {
      this.authCancelledOnce = false;
      this.showAuthGuide = false;
      hilog.info(LOG_DOMAIN, LOG_TAG, 'AuthGuideModal authorization succeeded, opening directory tree');
      this.pageStack.pushPathByName(ROUTE_DIRECTORY_TREE, new DirectoryNavParam(true));
    } else {
      this.authCancelledOnce = true;
      hilog.warn(LOG_DOMAIN, LOG_TAG, 'AuthGuideModal authorization cancelled by user');
    }
  }

  private dismissAuthGuide(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'AuthGuideModal dismissed, entering app unauthorized');
    this.showAuthGuide = false;
  }

  private promptAuthGuide(): void {
    this.authCancelledOnce = false;
    this.showAuthGuide = true;
  }

  private async openDirectory(): Promise<void> {
    try {
      const ok: boolean = await this.vm.ensureAuthorized();
      if (!ok) {
        return;
      }
      this.pageStack.pushPathByName(ROUTE_DIRECTORY_TREE, new DirectoryNavParam(false));
      hilog.info(LOG_DOMAIN, LOG_TAG, `directory opened, stack=${this.pageStack.size()}`);
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `openDirectory failed: ${e.code} ${e.message}`);
    }
  }

  private sidebarWidth(): number {
    if (this.windowWidth >= BP_WIDE) {
      return 236;
    }
    return 210;
  }

  private previewWidth(): number {
    if (this.windowWidth >= BP_WIDE) {
      return 312;
    }
    return 272;
  }

  private searchMaxWidth(): number {
    if (this.windowWidth >= BP_WIDE) {
      return 620;
    }
    if (this.windowWidth < BP_COMPACT) {
      return 340;
    }
    return 480;
  }

  private handleWindowResize(width: number): void {
    if (width <= 0 || Math.abs(width - this.windowWidth) < 4) {
      return;
    }
    const prevCompact: boolean = this.windowWidth < BP_COMPACT;
    const nextCompact: boolean = width < BP_COMPACT;
    this.windowWidth = width;
    // 跨断点自适应：窄窗自动收起右侧预览留出列表空间，拉宽后自动恢复（尊重用户手动操作）。
    if (!this.userToggledPanes && prevCompact !== nextCompact) {
      this.vm.showPreview = !nextCompact;
    }
  }

  build() {
    Stack() {
      HdsNavigation(this.pageStack) {
      Column() {
        // 顶部 2in1 一体化搜索与状态栏
        Row({ space: AppSpace.md }) {
          // 左侧：侧边栏开关 + 标题 + 「已索引 N 项」微胶囊 Tag（含小太阳旋转校准动效）
          Row({ space: AppSpace.sm }) {
            Stack() {
              SymbolGlyph($r('sys.symbol.line_3_horizontal'))
                .fontSize(17)
                .fontColor([this.vm.showSidebar ? AppColor.textEmphasize : AppColor.iconPrimary])
            }
            .width(34)
            .height(34)
            .borderRadius(9)
            .backgroundColor(this.vm.showSidebar ? AppColor.select : AppColor.fill)
            .onClick(() => {
              this.userToggledPanes = true;
              this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
                this.vm.toggleSidebar();
              });
            })

            Text('文件搜索')
              .fontSize(AppText.section)
              .fontWeight(FontWeight.Bold)
              .fontColor(AppColor.textPrimary)

            // 索引状态微胶囊 Tag（紧跟标题右侧）
            if (!this.vm.authorized) {
              Row({ space: 5 }) {
                Circle().width(6).height(6).fill(AppColor.warning)
                Text('未授权')
                  .fontSize(11)
                  .fontColor(AppColor.textSecondary)
              }
              .padding({ left: 9, right: 9, top: 4, bottom: 4 })
              .borderRadius(12)
              .backgroundColor(AppColor.fill)
              .onClick(() => {
                this.promptAuthGuide();
              })
            } else {
              Row({ space: 6 }) {
                if (this.vm.scanning || this.vm.calibrating) {
                  LoadingProgress()
                    .width(13)
                    .height(13)
                    .color(AppColor.brand)
                } else {
                  Circle()
                    .width(6)
                    .height(6)
                    .fill('#22C55E')
                }
                Text(this.vm.scanning
                  ? `扫描中 · ${this.vm.indexedCount}`
                  : (this.vm.calibrating ? `已索引 ${this.vm.indexedCount} 项 · 校准中` : `已索引 ${this.vm.indexedCount} 项`))
                  .fontSize(11)
                  .fontWeight(FontWeight.Medium)
                  .fontColor((this.vm.scanning || this.vm.calibrating) ? AppColor.textEmphasize : AppColor.textSecondary)
              }
              .padding({ left: 9, right: 10, top: 4, bottom: 4 })
              .borderRadius(12)
              .backgroundColor((this.vm.scanning || this.vm.calibrating) ? AppColor.select : AppColor.fill)
            }
          }

          // 中间：居中自适应胶囊搜索框
          Row() {
            Search({ value: this.vm.query, placeholder: '搜索文件名，空格分隔多词（如：鸿蒙 pdf）…' })
              .width('100%')
              .constraintSize({ maxWidth: this.searchMaxWidth() })
              .height(38)
              .borderRadius(AppRadius.search)
              .backgroundColor(AppColor.fill)
              .placeholderColor(AppColor.textTertiary)
              .placeholderFont({ size: AppText.body })
              .textFont({ size: AppText.body })
              .onChange((value: string) => {
                this.vm.onQueryChanged(value);
              })
          }
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)

          // 右侧：「重新扫描」在「预览」左边 + 目录管理
          Row({ space: AppSpace.sm }) {
            // 重新扫描按钮（位于预览按钮左侧）
            Row({ space: 5 }) {
              SymbolGlyph($r('sys.symbol.arrow_clockwise'))
                .fontSize(14)
                .fontColor([AppColor.iconPrimary])
                .symbolEffect(new BounceSymbolEffect(EffectScope.WHOLE, EffectDirection.UP), this.rescanBounce)
              if (this.windowWidth >= BP_COMPACT) {
                Text('重新扫描')
                  .fontSize(AppText.caption)
                  .fontColor(AppColor.textPrimary)
              }
            }
            .height(32)
            .padding({ left: 10, right: 10 })
            .borderRadius(10)
            .backgroundColor(AppColor.fill)
            .opacity((!this.vm.authorized || this.vm.scanning) ? 0.42 : 1.0)
            .enabled(this.vm.authorized && !this.vm.scanning)
            .onClick(() => {
              this.rescanBounce++;
              this.vm.rescan();
            })

            // 预览栏开关
            Row({ space: 5 }) {
              SymbolGlyph($r('sys.symbol.eye'))
                .fontSize(15)
                .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                .fontColor(this.vm.showPreview ? ['#0A59F7', '#60A5FA'] : [AppColor.iconSecondary])
              if (this.windowWidth >= BP_COMPACT) {
                Text('预览')
                  .fontSize(AppText.caption)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.vm.showPreview ? AppColor.textEmphasize : AppColor.textSecondary)
              }
            }
            .height(32)
            .padding({ left: 10, right: 10 })
            .borderRadius(10)
            .backgroundColor(this.vm.showPreview ? AppColor.select : AppColor.fill)
            .onClick(() => {
              this.userToggledPanes = true;
              this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
                this.vm.togglePreview();
              });
            })

            // 目录管理入口
            Stack() {
              SymbolGlyph($r('sys.symbol.folder'))
                .fontSize(16)
                .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                .fontColor(['#D97706', '#F59E0B'])
            }
            .width(32)
            .height(32)
            .borderRadius(10)
            .backgroundColor(AppColor.fill)
            .onClick(() => {
              this.openDirectory();
            })
          }
        }
        .width('100%')
        .height(56)
        .padding({ left: AppSpace.lg, right: AppSpace.lg })
        .backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
        .border({ width: { bottom: 0.5 }, color: { bottom: AppColor.divider } })

        // 主体三栏工作区（撑满剩余全部高度，无底部状态栏）
        Row() {
          if (this.vm.showSidebar) {
            SearchSidebar({
              vm: this.vm,
              sidebarWidth: this.sidebarWidth(),
              onManageDirs: () => {
                this.openDirectory();
              },
            })
          }

          // 中间：后缀筛选条 + 卡片式结果表
          Column({ space: AppSpace.sm }) {
            SearchFilterBar({ vm: this.vm })
            ResultList({
              vm: this.vm,
              listScroller: this.listScroller,
              scrollResetToken: this.vm.scrollResetToken,
              onRequestAuth: () => {
                this.promptAuthGuide();
              },
            })
          }
          .layoutWeight(1)
          .height('100%')
          .padding(AppSpace.md)

          // 右侧：可折叠快速预览面板（直接传 @Param item 与 selectedPath，100% 同步刷新）
          if (this.vm.showPreview) {
            Column() {
              PreviewPane({
                item: this.vm.selectedItem,
                selectedPath: this.vm.selectedPath,
                paneWidth: this.previewWidth(),
              })
            }
            .height('100%')
            .padding({ top: AppSpace.md, bottom: AppSpace.md, right: AppSpace.md })
          }
        }
        .width('100%')
        .layoutWeight(1)
        .backgroundColor(AppColor.pageAlt)
      }
      .width('100%')
      .height('100%')
      .backgroundColor(AppColor.pageAlt)
      .onAreaChange((_oldVal: Area, newVal: Area) => {
        this.handleWindowResize(Number(newVal.width));
      })
    }
    .width('100%')
    .height('100%')
    .hideTitleBar(true)
    .mode(NavigationMode.Stack)

      if (this.showAuthGuide && !this.vm.authorized) {
        AuthGuideModal({
          cancelledOnce: this.authCancelledOnce,
          authorizing: this.authorizing,
          onConfirm: () => {
            this.handleConfirmAuth();
          },
          onDismiss: () => {
            this.dismissAuthGuide();
          },
        })
      }
    }
    .width('100%')
    .height('100%')
  }
}
