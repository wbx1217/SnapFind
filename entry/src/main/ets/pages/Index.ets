import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  BlurStrategy, DividerShowType, HdsNavigation, HdsNavigationTitleMode, hdsMaterial,
} from '@kit.UIDesignKit';
import { promptAction } from '@kit.ArkUI';
import { LOG_DOMAIN, LOG_TAG } from '../common/constants/AppConfig';
import { ROUTE_DIRECTORY_TREE } from '../common/constants/Routes';
import { AppColor, AppRadius, AppSize, AppSpace, AppText } from '../common/theme/AppTheme';
import { EmptyNavParam } from '../common/model/NavParams';
import { ResultList } from '../components/ResultList';
import { ScanStatusPill } from '../components/ScanStatusPill';
import { SearchFilterBar } from '../components/SearchFilterBar';
import { SearchViewModel } from '../viewmodel/SearchViewModel';

/**
 * 首页：HdsNavigation 作为整个应用的导航根容器（起始版本 5.1.0(18)）。
 *
 * 标题栏交给系统：标题、副标题（索引状态）、右侧两个图标菜单（重新扫描 / 目录）
 * 都由 HdsNavigation 的 titleBar 绘制，滚动时自动叠底色与分割线。
 * 之前这里 hideTitleBar(true) + 自绘 Row，等于把 HDS 最值钱的那层关掉了。
 */
@Entry
@ComponentV2
struct Index {
  @Local vm: SearchViewModel = new SearchViewModel();
  /** 路由栈：根容器与子页面必须共享同一实例，子页面用 @Consumer 取。 */
  @Provider('pageInfos') pageStack: NavPathStack = new NavPathStack();
  /** 结果列表滚动器：绑定给标题栏，滚动时才触发底色/分割线变化。 */
  private listScroller: Scroller = new Scroller();
  /** 头部浮层（搜索区 + 筛选条）的总高，决定列表内容区从哪儿开始。 */
  private readonly headerHeight: number = AppSize.searchHeader;
  /**
   * 目录页「保存并返回」后通知首页重新读配置。
   *
   * 不用 pushPathByName 的 onPop：实测在 HdsNavigation 下出栈时不回调，
   * 首页拿不到刷新时机；显式回调的时序也更可控（保存成功才通知）。
   */
  @Provider('onDirectorySaved') onDirectorySaved: () => void = (): void => {
    this.vm.refreshSelection();
    this.showSavedToast();
  };

  aboutToAppear(): void {
    this.vm.initialize(this.getUIContext().getHostContext() as common.UIAbilityContext);
  }

  aboutToDisappear(): void {
    this.vm.destroy();
  }

  /**
   * 保存成功的一次性反馈。
   *
   * 用系统 toast 而不是 HdsSnackBar：后者在 2in1 浮动窗口里会把浮层锚到窗口偏上的位置，
   * 正好压住筛选胶囊。toast 由系统统一贴底，且不会拦点击。
   */
  private showSavedToast(): void {
    this.getUIContext().getPromptAction().showToast({
      message: '目录范围已保存',
      duration: 2000,
    });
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
      // 底层列表 + 顶层头部浮层。
      //
      // 浮层是一整块不透明底：搜索区与筛选条同色连成一块，列表滚到这儿被干净截断。
      // 不做模糊/玻璃——在 2in1 模拟器上它要么完全不透明、要么把内容硬切，
      // 且会让首行的悬停圆角看起来被压掉。标题栏的材质是 HDS 自己的策略，与这里无关。
      Stack({ alignContent: Alignment.Top }) {
        ResultList({
          vm: this.vm,
          listScroller: this.listScroller,
          topInset: this.headerHeight,
          scrollResetToken: this.vm.scrollResetToken,
        })

        // 扫描状态 pill：底部居中悬浮，叠在列表之上。
        // 单独一层 Stack 是为了让它对齐到底部；外层 Stack 是 Top 对齐。
        Stack({ alignContent: Alignment.Bottom }) {
          ScanStatusPill({
            phase: this.vm.scanPhase,
            progress: this.vm.progress,
            metaDependent: this.vm.sortOrder.dependsOnMeta(),
          })
        }
        .width('100%')
        .height('100%')
        .hitTestBehavior(HitTestMode.Transparent)

        Column() {
          // 不透明区：搜索框连同它的留白，背后不留缝，列表不会从这儿透出来。
          Column() {
            Search({ value: this.vm.query, placeholder: '搜索文件名，空格分隔关键词' })
              .width('100%')
              .height(40)
              .borderRadius(AppRadius.search)
              .backgroundColor(AppColor.fill)
              .placeholderColor(AppColor.textTertiary)
              .placeholderFont({ size: AppText.body })
              .textFont({ size: AppText.body })
              .onChange((value: string) => {
                this.vm.onQueryChanged(value);
              })
          }
          .width('100%')
          .padding({ left: AppSpace.xl, right: AppSpace.xl, top: AppSpace.md, bottom: AppSpace.md })
          .backgroundColor(AppColor.page)

          // 筛选条：纯色不透明，与上方搜索区同色连成一块。
          SearchFilterBar({ vm: this.vm })
        }
        .width('100%')
        // 浮层空白处不吞手势：否则在窗口上半部分起手拖不动列表，
        // 用户会觉得「列表只能从腰以下才能滚」。胶囊/搜索框自己的点击不受影响。
        .hitTestBehavior(HitTestMode.Transparent)
      }
      .width('100%')
      .height('100%')
      .backgroundColor(AppColor.page)
    }
    .titleBar({
      content: {
        title: {
          mainTitle: '文件搜索',
          subTitle: this.vm.statusLabel(),
        },
        menu: {
          value: [
            {
              content: {
                icon: $r('sys.symbol.arrow_clockwise'),
                label: '重新扫描',
                // 扫描中自动置灰：这是最直接的防重复点击，也是「点了有反应」的一半。
                isEnabled: !this.vm.scanning,
                action: (): void => {
                  this.vm.rescan();
                },
              },
            },
            {
              content: {
                icon: $r('sys.symbol.folder'),
                label: '目录',
                componentId: 'openDirectoryButton',
                action: (): void => {
                  this.openDirectory();
                },
              },
            },
          ],
        },
        // 静止的分割线：滚动时标题栏不再自己变色/浮出阴影，避免“一滚就变样”。
        divider: { showType: DividerShowType.ON },
      },
      // 关键：标题栏被声明为组件级安全区，内容区才会从标题栏下方开始。
      // 不设这一项时标题栏是浮在内容之上的，搜索框会被盖住。
      enableComponentSafeArea: true,
      style: {
        originalStyle: {
          backgroundStyle: { backgroundColor: AppColor.page },
          // 标题栏图标默认带一层浅底方块，两个并排时显得重；
          // 系统应用的做法是透明底 + 主图标色，只留图标本身。
          contentStyle: {
            menuStyle: { backgroundColor: Color.Transparent, iconColor: AppColor.iconPrimary },
          },
        },
        // 标题栏材质走 HDS 自己的策略，不自己叠 blurStyle：
        // ADAPTIVE = 由系统按设备能力决定用不用玻璃，能力不足时自动退回纯色。
        // 材质常开、滚动效果关掉——滚动前后外观一致，不会再出现“一滚就变样”。
        blurStrategy: BlurStrategy.ADAPTIVE,
        systemMaterialEffect: {
          materialType: hdsMaterial.MaterialType.ADAPTIVE,
          materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE,
        },
        scrollEffectOpts: { enableScrollEffect: false },
      },
    })
    // 内容区滚动只认这个 Scroller，否则标题栏永远停在“未滚动”状态。
    .bindToScrollable([this.listScroller])
    .titleMode(HdsNavigationTitleMode.MINI)
    // 首页是栈底，没有可返回的目标；不显式关闭时系统仍会画出返回箭头。
    .hideBackButton(true)
    // 2in1 宽屏下默认 Auto 会走分栏，把首页压进 240vp 的 navBar，按钮会被裁掉。
    // 目录页自身已是左右分栏，再套一层分栏只会更挤，所以固定单栏栈。
    .mode(NavigationMode.Stack)
  }
}
