import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { KeyCode } from '@kit.InputKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { HdsNavigation } from '@kit.UIDesignKit';
import { LOG_DOMAIN, LOG_TAG } from '../common/constants/AppConfig';
import { KIND_FOLDER } from '../common/constants/SearchKinds';
import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { DirectoryScopeSheet } from '../components/DirectoryScopeSheet';
import { IndexStatusPill } from '../components/IndexStatusPill';
import { PreviewPane } from '../components/PreviewPane';
import { ResultList } from '../components/ResultList';
import { SearchFilterBar } from '../components/SearchFilterBar';
import { SearchSidebar } from '../components/SearchSidebar';
import { ResultItem } from '../data/model/ResultItem';
import { FileActionService } from '../data/service/FileActionService';
import { SearchViewModel } from '../viewmodel/SearchViewModel';

const MAIN_SEARCH_ID: string = 'main_search_input';
const WORKSPACE_FOCUS_ID: string = 'workspace_focus_anchor';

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
  @Local showScopeSheet: boolean = false;
  @Local scopeInitialSetup: boolean = false;
  @Local scopeCloseToken: number = 0;
  private listScroller: Scroller = new Scroller();
  private userToggledPanes: boolean = false;
  private searchInputFocused: boolean = false;
  private customExtFocused: boolean = false;

  private handleDirectorySaved(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'handleDirectorySaved callback triggered');
    this.vm.refreshSelection();
    try {
      this.getUIContext().getPromptAction().showToast({
        message: '索引范围已保存',
        duration: 1800,
      });
    } catch (_err) {
      // ignore
    }
  }

  aboutToAppear(): void {
    this.initApp();
  }

  aboutToDisappear(): void {
    this.vm.destroy();
  }

  private async initApp(): Promise<void> {
    const started: number = Date.now();
    hilog.info(LOG_DOMAIN, LOG_TAG, 'Index initApp start');
    const freshlyAuthorized: boolean = await this.vm.initialize(
      this.getUIContext().getHostContext() as common.UIAbilityContext
    );
    hilog.info(LOG_DOMAIN, LOG_TAG,
      `Index initApp done in ${Date.now() - started}ms, authorized=${this.vm.authorized}, freshly=${freshlyAuthorized}`);
    if (freshlyAuthorized) {
      this.openScopeSheet(true);
    }
  }

  private async requestAuthorize(): Promise<void> {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'requestAuthorize start');
    const ok: boolean = await this.vm.authorizeRoot();
    if (ok) {
      this.openScopeSheet(true);
    }
  }

  private openScopeSheet(initialSetup: boolean): void {
    this.focusWorkspace();
    this.scopeInitialSetup = initialSetup;
    this.scopeCloseToken = 0;
    this.getUIContext().animateTo({ duration: 260, curve: Curve.Friction }, () => {
      this.showScopeSheet = true;
    });
  }

  /**
   * 将系统焦点平滑移交至工作台隐形锚点：
   * - 让搜索框 / 自定义后缀输入框立刻失焦（消除点击结果行后光标仍滞留输入框的问题）；
   * - 保持焦点链落在主 Stack 内，确保后续 ↑/↓、Space 预览、Enter 打开、Esc、Ctrl+F 100% 可响应；
   * - 锚点尺寸为 0×0，不会在界面上绘制多余的默认蓝色焦点框。
   */
  private focusWorkspace(): void {
    try {
      this.getUIContext().getFocusController().requestFocus(WORKSPACE_FOCUS_ID);
    } catch (_err) {
      // ignore focus error
    }
  }

  private closeScopeSheet(): void {
    this.getUIContext().animateTo({ duration: 220, curve: Curve.Friction }, () => {
      this.showScopeSheet = false;
      this.scopeInitialSetup = false;
    });
  }

  private requestCloseScopeSheet(): void {
    this.scopeCloseToken += 1;
  }

  private async openDirectory(): Promise<void> {
    if (this.showScopeSheet) {
      this.requestCloseScopeSheet();
      return;
    }
    try {
      const wasAuthorized: boolean = this.vm.authorized;
      const ok: boolean = await this.vm.ensureAuthorized();
      if (!ok) {
        return;
      }
      this.openScopeSheet(!wasAuthorized);
      hilog.info(LOG_DOMAIN, LOG_TAG, `directory scope sheet opened, initialSetup=${!wasAuthorized}`);
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `openDirectory failed: ${e.code} ${e.message}`);
    }
  }

  private scopeSheetWidth(): number {
    if (this.windowWidth >= BP_WIDE) {
      return 740;
    }
    return Math.min(Math.max(this.windowWidth - 72, 560), 680);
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

  /**
   * 桌面端键盘快捷键：
   * - Ctrl + F：聚焦搜索框
   * - Esc：半模态开着时关闭半模态；焦点在自定义后缀框时失焦；有搜索词时清空搜索词；否则让搜索框失焦
   * - ↑ / ↓：切换选中结果并滚动至视口内（若焦点仍在搜索框则自动移交至工作台，紧接着可直接 Space 预览 / Enter 打开）
   * - Enter：用默认应用打开当前选中文件/目录（搜索框内由 onSubmit 承接，自定义后缀框内让给提交后缀，互不重复）
   * - Space：非文本输入态下调用系统 PreviewKit 快速预览当前选中文件
   */
  private handleKeyEvent(event: KeyEvent): void {
    if (event.type !== KeyType.Down) {
      return;
    }
    // 右侧半模态打开时，Esc 触发安全关闭，其余快捷键不穿透到主列表。
    if (this.showScopeSheet) {
      if (event.keyCode === KeyCode.KEYCODE_ESCAPE) {
        this.requestCloseScopeSheet();
        event.stopPropagation();
      }
      return;
    }
    // 仅在主页处于栈顶时响应，避免在子页面误触。
    if (this.pageStack.size() > 0) {
      return;
    }

    let ctrlPressed: boolean = false;
    try {
      ctrlPressed = event.getModifierKeyState !== undefined && event.getModifierKeyState(['Ctrl']);
    } catch (_err) {
      ctrlPressed = false;
    }

    if (ctrlPressed && event.keyCode === KeyCode.KEYCODE_F) {
      try {
        this.getUIContext().getFocusController().requestFocus(MAIN_SEARCH_ID);
      } catch (_err) {
        // ignore focus error
      }
      event.stopPropagation();
      return;
    }

    if (event.keyCode === KeyCode.KEYCODE_ESCAPE) {
      if (this.customExtFocused) {
        this.focusWorkspace();
        event.stopPropagation();
        return;
      }
      if (this.vm.query.length > 0) {
        this.vm.onQueryChanged('');
        event.stopPropagation();
        return;
      }
      if (this.searchInputFocused) {
        this.focusWorkspace();
        event.stopPropagation();
      }
      return;
    }

    if (event.keyCode === KeyCode.KEYCODE_DPAD_DOWN) {
      if (this.customExtFocused) {
        return;
      }
      if (this.searchInputFocused) {
        this.focusWorkspace();
      }
      const idx: number = this.vm.moveSelection(1);
      if (idx >= 0) {
        this.scrollSelectionIntoView(idx);
        event.stopPropagation();
      }
      return;
    }

    if (event.keyCode === KeyCode.KEYCODE_DPAD_UP) {
      if (this.customExtFocused) {
        return;
      }
      if (this.searchInputFocused) {
        this.focusWorkspace();
      }
      const idx: number = this.vm.moveSelection(-1);
      if (idx >= 0) {
        this.scrollSelectionIntoView(idx);
        event.stopPropagation();
      }
      return;
    }

    if ((event.keyCode === KeyCode.KEYCODE_ENTER || event.keyCode === KeyCode.KEYCODE_NUMPAD_ENTER)
      && !this.searchInputFocused && !this.customExtFocused) {
      if (this.openCurrentSelection()) {
        event.stopPropagation();
      }
      return;
    }

    if (event.keyCode === KeyCode.KEYCODE_SPACE && !this.searchInputFocused && !this.customExtFocused) {
      const target: ResultItem | null = this.vm.selectedItem;
      if (target !== null && (target.hit.kind & KIND_FOLDER) === 0) {
        this.previewSelectedByKey(target);
        event.stopPropagation();
      }
    }
  }

  /** 打开当前选中项；若尚未选中但列表非空，自动选中并打开首项。 */
  private openCurrentSelection(): boolean {
    let target: ResultItem | null = this.vm.selectedItem;
    if (target === null && this.vm.hits.length > 0) {
      const first: ResultItem = this.vm.hits[0];
      this.vm.selectItem(first);
      target = first;
    }
    if (target === null) {
      return false;
    }
    this.openSelectedByKey(target);
    return true;
  }

  private scrollSelectionIntoView(index: number): void {
    try {
      this.listScroller.scrollToIndex(index, true, ScrollAlign.AUTO);
    } catch (_err) {
      // ignore scroll error
    }
  }

  private async openSelectedByKey(item: ResultItem): Promise<void> {
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const isFolder: boolean = (item.hit.kind & KIND_FOLDER) !== 0;
    const ok: boolean = await FileActionService.openFile(context, item.path, isFolder);
    if (!ok) {
      try {
        this.getUIContext().getPromptAction().showToast({
          message: '未找到可打开此文件的应用',
          duration: 1600,
        });
      } catch (_err) {
        // ignore
      }
    }
  }

  private async previewSelectedByKey(item: ResultItem): Promise<void> {
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.previewFile(context, item.path, item.hit.name);
    if (!ok) {
      try {
        this.getUIContext().getPromptAction().showToast({
          message: '该文件类型暂不支持系统快速预览',
          duration: 1600,
        });
      } catch (_err) {
        // ignore
      }
    }
  }

  build() {
    HdsNavigation(this.pageStack) {
      Stack({ alignContent: Alignment.End }) {
        // 0×0 隐形焦点承接锚点：点击结果行/侧栏/筛选区时接收焦点，不绘制蓝框且保持快捷键链不断裂
        Row()
          .id(WORKSPACE_FOCUS_ID)
          .width(0)
          .height(0)
          .focusable(true)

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
            .backgroundColor(this.vm.showSidebar ? AppColor.select : AppColor.surface)
            .border({ width: 0.6, color: this.vm.showSidebar ? AppColor.selectBorder : AppColor.cardBorder })
            .hoverEffect(HoverEffect.Highlight)
            .onClick(() => {
              this.userToggledPanes = true;
              this.getUIContext().animateTo({ duration: 240, curve: Curve.Friction }, () => {
                this.vm.toggleSidebar();
              });
            })

            Text('文件搜索')
              .fontSize(AppText.section)
              .fontWeight(FontWeight.Bold)
              .fontColor(AppColor.textPrimary)

            if (this.vm.initialized && !this.vm.authorized) {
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
                this.requestAuthorize();
              })
            }
          }

          // 中间：居中自适应胶囊搜索框
          Row() {
            Search({ value: this.vm.query, placeholder: '搜索文件名，空格分隔多词（如：鸿蒙 pdf）…' })
              .id(MAIN_SEARCH_ID)
              .width('100%')
              .constraintSize({ maxWidth: this.searchMaxWidth() })
              .height(38)
              .borderRadius(AppRadius.search)
              .backgroundColor(AppColor.surface)
              .border({ width: 0.6, color: AppColor.cardBorder })
              .placeholderColor(AppColor.textTertiary)
              .placeholderFont({ size: AppText.body })
              .textFont({ size: AppText.body })
              .onFocus(() => {
                this.searchInputFocused = true;
              })
              .onBlur(() => {
                this.searchInputFocused = false;
              })
              .onChange((value: string) => {
                this.vm.onQueryChanged(value);
              })
              .onSubmit(() => {
                this.openCurrentSelection();
              })
          }
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)

          // 右侧：一体化索引状态/重扫翻页胶囊（在预览左边）+ 预览 + 目录管理
          Row({ space: AppSpace.sm }) {
            IndexStatusPill({
              authorized: this.vm.authorized,
              scanning: this.vm.scanning,
              calibrating: this.vm.calibrating,
              indexedCount: this.vm.indexedCount,
              onRescan: () => {
                this.vm.rescan();
              },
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
            .backgroundColor(this.vm.showPreview ? AppColor.select : AppColor.surface)
            .border({ width: 0.6, color: this.vm.showPreview ? AppColor.selectBorder : AppColor.cardBorder })
            .hoverEffect(HoverEffect.Highlight)
            .onClick(() => {
              this.userToggledPanes = true;
              this.getUIContext().animateTo({ duration: 240, curve: Curve.Friction }, () => {
                this.vm.togglePreview();
              });
            })

            // 索引范围半模态入口
            Row({ space: 5 }) {
              SymbolGlyph($r('sys.symbol.folder'))
                .fontSize(15)
                .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                .fontColor(['#D97706', '#F59E0B'])
              Text('范围')
                .fontSize(AppText.caption)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.showScopeSheet ? AppColor.textEmphasize : AppColor.textSecondary)
            }
            .height(32)
            .padding({ left: 10, right: 10 })
            .borderRadius(10)
            .backgroundColor(this.showScopeSheet ? AppColor.select : AppColor.surface)
            .border({ width: 0.6, color: this.showScopeSheet ? AppColor.selectBorder : AppColor.cardBorder })
            .hoverEffect(HoverEffect.Highlight)
            .onClick(() => {
              this.openDirectory();
            })
          }
        }
        .width('100%')
        .height(56)
        .padding({ left: AppSpace.lg, right: AppSpace.lg })
        .backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
        .border({ width: { bottom: 0.5 }, color: { bottom: AppColor.cardBorder } })

        // 主体三栏工作区（撑满剩余全部高度，左右侧栏带推拉滑入/滑出动效）
        Row() {
          if (this.vm.showSidebar) {
            Column() {
              SearchSidebar({
                vm: this.vm,
                sidebarWidth: this.sidebarWidth(),
                onInteract: () => {
                  this.focusWorkspace();
                },
              })
            }
            .height('100%')
            .transition(
              TransitionEffect.move(TransitionEdge.START)
                .combine(TransitionEffect.OPACITY)
                .animation({ duration: 240, curve: Curve.Friction })
            )
          }

          // 中间：后缀筛选条 + 卡片式结果表
          Column({ space: AppSpace.sm }) {
            SearchFilterBar({
              vm: this.vm,
              onCustomFocusChange: (focused: boolean) => {
                this.customExtFocused = focused;
              },
              onInteract: () => {
                this.focusWorkspace();
              },
            })
            ResultList({
              vm: this.vm,
              listScroller: this.listScroller,
              scrollResetToken: this.vm.scrollResetToken,
              onRequestAuth: () => {
                this.requestAuthorize();
              },
              onRowInteract: () => {
                this.focusWorkspace();
              },
            })
          }
          .layoutWeight(1)
          .height('100%')
          .padding(AppSpace.md)

          // 右侧：可折叠快速预览面板（从右侧平滑推入/收回）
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
            .transition(
              TransitionEffect.move(TransitionEdge.END)
                .combine(TransitionEffect.OPACITY)
                .animation({ duration: 240, curve: Curve.Friction })
            )
          }
        }
        .width('100%')
        .layoutWeight(1)
        .backgroundColor(AppColor.pageAlt)
        .clip(true)
      }
        .width('100%')
        .height('100%')
        .backgroundColor(AppColor.pageAlt)

        // 右侧滑出式「索引范围」半模态（半透明遮罩 + 悬浮圆角抽屉）
        if (this.showScopeSheet) {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor('rgba(15, 23, 42, 0.20)')
            .transition(
              TransitionEffect.OPACITY
                .animation({ duration: 220, curve: Curve.EaseOut })
            )
            .onClick(() => {
              this.requestCloseScopeSheet();
            })

          Column() {
            DirectoryScopeSheet({
              initialSetup: this.scopeInitialSetup,
              sheetWidth: this.scopeSheetWidth(),
              closeRequestToken: this.scopeCloseToken,
              onClose: () => {
                this.closeScopeSheet();
              },
              onSaved: () => {
                this.handleDirectorySaved();
              },
            })
          }
          .height('100%')
          .padding({ top: AppSpace.md, bottom: AppSpace.md, right: AppSpace.md })
          .transition(
            TransitionEffect.move(TransitionEdge.END)
              .combine(TransitionEffect.OPACITY)
              .animation({ duration: 260, curve: Curve.Friction })
          )
        }
      }
      .width('100%')
      .height('100%')
      .onAreaChange((_oldVal: Area, newVal: Area) => {
        this.handleWindowResize(Number(newVal.width));
      })
      .onKeyEvent((event: KeyEvent) => {
        this.handleKeyEvent(event);
      })
    }
    .width('100%')
    .height('100%')
    .hideTitleBar(true)
    .mode(NavigationMode.Stack)
  }
}
