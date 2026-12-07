import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { KeyCode } from '@kit.InputKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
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
  @Local windowWidth: number = 1080;
  @Local showScopeSheet: boolean = false;
  @Local scopeInitialSetup: boolean = false;
  @Local scopeCloseToken: number = 0;
  private listScroller: Scroller = new Scroller();
  private searchController: SearchController = new SearchController();
  private userToggledPanes: boolean = false;
  private searchInputFocused: boolean = false;
  private customExtFocused: boolean = false;
  private workspaceFocused: boolean = false;
  private disposed: boolean = false;
  private authorizing: boolean = false;
  private openingDirectory: boolean = false;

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
    this.disposed = false;
    this.initApp();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    FileActionService.clearActiveKnockShare();
    this.vm.destroy();
  }

  private async initApp(): Promise<void> {
    const started: number = Date.now();
    hilog.info(LOG_DOMAIN, LOG_TAG, 'Index initApp start');
    await this.vm.initialize(
      this.getUIContext().getHostContext() as common.UIAbilityContext
    );
    if (this.disposed) {
      return;
    }
    hilog.info(LOG_DOMAIN, LOG_TAG,
      `Index initApp done in ${Date.now() - started}ms, authorized=${this.vm.authorized}`);
  }

  private async requestAuthorize(): Promise<void> {
    if (this.authorizing || this.openingDirectory || this.disposed) {
      return;
    }
    this.authorizing = true;
    try {
      hilog.info(LOG_DOMAIN, LOG_TAG, 'requestAuthorize start');
      const ok: boolean = await this.vm.authorizeRoot();
      if (ok && !this.disposed && !this.showScopeSheet) {
        this.openScopeSheet(true);
      }
    } finally {
      this.authorizing = false;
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
   * - 先调用 searchController.stopEditing() 强制退出搜索框编辑态、熄灭光标；
   * - 再将焦点请求到具备真实非零尺寸（1×1，opacity=0，HitTestMode.None）的锚点节点
   *   （ArkUI FocusManager 会静默拒绝 0×0 节点的 requestFocus），确保焦点链稳稳落在主 Stack 内，
   *   后续 ↑/↓、Space 预览、Enter 打开、Esc、Ctrl+F 100% 可响应且界面无多余蓝框。
   */
  private focusWorkspace(): void {
    try {
      this.searchController.stopEditing();
    } catch (_err) {
      // ignore
    }
    this.searchInputFocused = false;
    this.customExtFocused = false;
    try {
      this.getUIContext().getFocusController().requestFocus(WORKSPACE_FOCUS_ID);
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(LOG_DOMAIN, LOG_TAG, `focusWorkspace requestFocus failed: ${e.code} ${e.message}`);
    }
  }

  private focusSearch(): void {
    try {
      this.getUIContext().getFocusController().requestFocus(MAIN_SEARCH_ID);
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(LOG_DOMAIN, LOG_TAG, `focusSearch requestFocus failed: ${e.code} ${e.message}`);
    }
  }

  private closeScopeSheet(): void {
    this.getUIContext().animateTo({ duration: 220, curve: Curve.Friction }, () => {
      this.showScopeSheet = false;
      this.scopeInitialSetup = false;
    });
    this.focusWorkspace();
  }

  private requestCloseScopeSheet(): void {
    this.scopeCloseToken += 1;
  }

  private async openDirectory(): Promise<void> {
    if (this.disposed) {
      return;
    }
    if (this.showScopeSheet) {
      this.requestCloseScopeSheet();
      return;
    }
    if (this.openingDirectory || this.authorizing) {
      return;
    }
    this.openingDirectory = true;
    try {
      const wasAuthorized: boolean = this.vm.authorized;
      const ok: boolean = await this.vm.ensureAuthorized();
      if (!ok || this.disposed || this.showScopeSheet) {
        return;
      }
      this.openScopeSheet(!wasAuthorized);
      hilog.info(LOG_DOMAIN, LOG_TAG, `directory scope sheet opened, initialSetup=${!wasAuthorized}`);
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `openDirectory failed: ${e.code} ${e.message}`);
    } finally {
      this.openingDirectory = false;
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

  /**
   * 顶栏左区宽度（始终返回确定数值，确保侧边栏展开/收起时可平滑补间动画）：
   * - 侧边栏展开时与 sidebarWidth() 严格等宽，使右侧搜索框左边缘与下方结果列像素级纵轴对齐；
   * - 侧边栏收起时平滑收拢至按钮 + 标题（及未授权胶囊）的紧凑宽度。
   */
  private topbarLeftWidth(): number {
    if (this.vm.showSidebar) {
      return this.sidebarWidth();
    }
    if (this.vm.initialized && !this.vm.authorized) {
      return 164;
    }
    return 98;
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
   * 搜索框前置按键拦截（优先于输入法与 Search 内部处理）：
   * 仅拦截「无任何修饰键」的 ↑/↓ 与 Esc，严格放行 Ctrl/Alt/Shift/Meta(Logo) 一切组合键
   * （如 Ctrl+C/V/A/X/Z、Shift+↑/↓、Ctrl+Space、Logo+↑/↓ 等），避免与系统或编辑快捷键冲突。
   */
  private handleSearchPreImeKey(event: KeyEvent): boolean {
    if (event.type !== KeyType.Down || this.showScopeSheet) {
      return false;
    }

    let ctrlPressed: boolean = false;
    let altPressed: boolean = false;
    let shiftPressed: boolean = false;
    const metaPressed: boolean = event.metaKey !== 0;
    try {
      if (event.getModifierKeyState !== undefined) {
        ctrlPressed = event.getModifierKeyState(['Ctrl']);
        altPressed = event.getModifierKeyState(['Alt']);
        shiftPressed = event.getModifierKeyState(['Shift']);
      }
    } catch (_err) {
      ctrlPressed = false;
      altPressed = false;
      shiftPressed = false;
    }

    // 任意修饰键按下时全部交由输入法、文本框或系统处理，绝不抢占。
    if (ctrlPressed || altPressed || shiftPressed || metaPressed) {
      return false;
    }

    if (event.keyCode === KeyCode.KEYCODE_DPAD_DOWN || event.keyCode === KeyCode.KEYCODE_DPAD_UP) {
      const delta: number = event.keyCode === KeyCode.KEYCODE_DPAD_DOWN ? 1 : -1;
      const idx: number = this.vm.moveSelection(delta);
      if (idx >= 0) {
        this.focusWorkspace();
        this.scrollSelectionIntoView(idx);
        return true;
      }
      return false;
    }

    if (event.keyCode === KeyCode.KEYCODE_ESCAPE) {
      if (this.vm.query.length > 0) {
        this.vm.onQueryChanged('');
      } else {
        this.focusWorkspace();
      }
      return true;
    }

    return false;
  }

  /**
   * 桌面端键盘快捷键（严格隔离 Alt / Meta(Logo) 及修饰键，绝不与系统快捷键或文本编辑快捷键冲突）：
   * - Ctrl + F：聚焦搜索框
   * - Ctrl + Shift + C：非文本编辑态下复制当前选中搜索结果的完整文件路径
   * - Esc（无修饰键）：半模态开着时关闭半模态；焦点在自定义后缀框时失焦；有搜索词时清空搜索词；否则让搜索框失焦
   * - ↑ / ↓（无修饰键）：切换选中结果并滚动至视口内
   * - Enter（无修饰键）：工作台获焦时用默认应用打开当前选中文件/目录
   * - Space（无修饰键）：工作台获焦时调用系统 PreviewKit 快速预览当前选中文件
   */
  private handleKeyEvent(event: KeyEvent): void {
    if (event.type !== KeyType.Down) {
      return;
    }

    let ctrlPressed: boolean = false;
    let altPressed: boolean = false;
    let shiftPressed: boolean = false;
    const metaPressed: boolean = event.metaKey !== 0;
    try {
      if (event.getModifierKeyState !== undefined) {
        ctrlPressed = event.getModifierKeyState(['Ctrl']);
        altPressed = event.getModifierKeyState(['Alt']);
        shiftPressed = event.getModifierKeyState(['Shift']);
      }
    } catch (_err) {
      ctrlPressed = false;
      altPressed = false;
      shiftPressed = false;
    }

    // 严禁拦截任何带 Alt 或系统 Logo(Meta) 键的组合快捷键。
    if (altPressed || metaPressed) {
      return;
    }

    const noModifier: boolean = !ctrlPressed && !shiftPressed;

    // 右侧半模态打开时，仅无修饰键 Esc 触发安全关闭，其余快捷键不穿透到主列表。
    if (this.showScopeSheet) {
      if (noModifier && event.keyCode === KeyCode.KEYCODE_ESCAPE) {
        this.requestCloseScopeSheet();
        event.stopPropagation();
      }
      return;
    }

    if (ctrlPressed && shiftPressed && event.keyCode === KeyCode.KEYCODE_C) {
      const target: ResultItem | null = this.vm.selectedItem;
      if (target !== null) {
        this.copySelectedPathByKey(target);
        event.stopPropagation();
      }
      return;
    }

    if (ctrlPressed && !shiftPressed && event.keyCode === KeyCode.KEYCODE_F) {
      try {
        this.getUIContext().getFocusController().requestFocus(MAIN_SEARCH_ID);
      } catch (_err) {
        // ignore focus error
      }
      event.stopPropagation();
      return;
    }

    // 以下均为纯单键快捷键，存在 Ctrl/Shift 修饰键时一律放行（保护 Ctrl+Space、Shift+↑/↓、Ctrl+C/V/A 等）。
    if (!noModifier) {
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

    // 仅当焦点位于工作台锚点（非搜索框、非后缀输入框、也非 Tab 聚焦的其他可点击控件）时，
    // 才由全局承接 Enter 打开与 Space 快速预览，防止按钮获焦按键时双重触发。
    if ((event.keyCode === KeyCode.KEYCODE_ENTER || event.keyCode === KeyCode.KEYCODE_NUMPAD_ENTER)
      && this.workspaceFocused && !this.searchInputFocused && !this.customExtFocused) {
      if (this.openCurrentSelection()) {
        event.stopPropagation();
      }
      return;
    }

    if (event.keyCode === KeyCode.KEYCODE_SPACE
      && this.workspaceFocused && !this.searchInputFocused && !this.customExtFocused) {
      const target: ResultItem | null = this.vm.selectedItem;
      if (target !== null && (target.hit.kind & KIND_FOLDER) === 0) {
        this.previewSelectedByKey(target);
        event.stopPropagation();
      }
    }
  }

  /** 打开当前选中项；先冲刷挂起的防抖查询，避免快速输入后按 Enter 误开旧结果。 */
  private openCurrentSelection(): boolean {
    this.vm.flushPendingSearch();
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

  private async copySelectedPathByKey(item: ResultItem): Promise<void> {
    const ok: boolean = await FileActionService.copyPath(item.path);
    try {
      this.getUIContext().getPromptAction().showToast({
        message: ok ? '已复制文件路径' : '复制路径失败',
        duration: 1400,
      });
    } catch (_err) {
      // ignore
    }
  }

  private showToast(msg: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({
        message: msg,
        duration: 1600,
      });
    } catch (_err) {
      // ignore
    }
  }

  private async openSelectedByKey(item: ResultItem): Promise<void> {
    const isFolder: boolean = item.isFolder;
    if (item.failed || !FileActionService.fileExists(item.path)) {
      this.showToast(isFolder ? '文件夹不存在，可能已被移动或删除' : '文件不存在，可能已被移动或删除');
      return;
    }
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.openFile(context, item.path, isFolder);
    if (!ok) {
      this.showToast(isFolder ? '打开文件夹失败' : '未找到可打开此文件的应用');
    }
  }

  private async previewSelectedByKey(item: ResultItem): Promise<void> {
    if (item.failed || !FileActionService.fileExists(item.path)) {
      this.showToast('文件不存在，可能已被移动或删除');
      return;
    }
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.previewFile(context, item.path, item.hit.name);
    if (!ok) {
      this.showToast('该文件类型暂不支持系统快速预览');
    }
  }

  build() {
    Stack({ alignContent: Alignment.End }) {
      // 1×1 透明且不拦截点击的焦点承接锚点（必须非零尺寸，ArkUI 才允许 requestFocus 成功）
      Row()
        .id(WORKSPACE_FOCUS_ID)
        .width(1)
        .height(1)
        .opacity(0)
        .hitTestBehavior(HitTestMode.None)
        .focusable(true)
        .onFocus(() => {
          this.workspaceFocused = true;
        })
        .onBlur(() => {
          this.workspaceFocused = false;
        })

        Column() {
        // 顶部 2in1 一体化搜索与状态栏（左区与侧边栏同宽，搜索框左边缘与结果列垂直对齐）
        Row() {
          // 左侧：侧边栏开关 + 标题（展开态宽度 = sidebarWidth，与下方侧边栏内边距及右分割线纵轴对齐）
          Row({ space: AppSpace.sm }) {
            Stack() {
              SymbolGlyph($r('sys.symbol.line_3_horizontal'))
                .fontSize(16)
                .fontColor([AppColor.iconPrimary])
            }
            .width(32)
            .height(32)
            .borderRadius(10)
            .accessibilityText('切换侧边栏')
            .backgroundColor(AppColor.surface)
            .border({ width: 0.6, color: AppColor.cardBorder })
            .hoverEffect(HoverEffect.Highlight)
            .stateStyles({
              pressed: {
                .backgroundColor(AppColor.fill)
              },
            })
            .onClick(() => {
              this.userToggledPanes = true;
              this.getUIContext().animateTo({ duration: 240, curve: Curve.Friction }, () => {
                this.vm.toggleSidebar();
              });
            })

            Text('闪搜')
              .fontSize(AppText.section)
              .fontWeight(FontWeight.Bold)
              .fontColor(AppColor.textPrimary)
              .maxLines(1)

            if (this.vm.initialized && !this.vm.authorized) {
              Row({ space: 5 }) {
                Row().width(6).height(6).borderRadius(3).backgroundColor(AppColor.warning)
                Text('未授权')
                  .fontSize(AppText.micro)
                  .fontColor(AppColor.textSecondary)
                  .maxLines(1)
              }
              .padding({ left: 9, right: 9, top: 4, bottom: 4 })
              .borderRadius(12)
              .accessibilityText('尚未授权个人目录，点击授权')
              .backgroundColor(AppColor.fill)
              .onClick(() => {
                this.requestAuthorize();
              })
            }
          }
          .width(this.topbarLeftWidth())
          .height('100%')
          .padding({ left: AppSpace.md, right: AppSpace.sm })
          .justifyContent(FlexAlign.Start)
          .alignItems(VerticalAlign.Center)

          // 中间：左锚定搜索框（左留 AppSpace.md 与下方结果列表卡片左边界像素级对齐，永不被右侧推挤）
          Row() {
            Search({
              value: this.vm.query,
              placeholder: '搜索文件名，空格分隔多词（如：鸿蒙 pdf）…',
              controller: this.searchController,
            })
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
              .copyOption(CopyOptions.LocalDevice)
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
              .onKeyPreIme((event: KeyEvent): boolean => this.handleSearchPreImeKey(event))
          }
          .layoutWeight(1)
          .padding({ left: AppSpace.md, right: AppSpace.md })
          .justifyContent(FlexAlign.Start)
          .alignItems(VerticalAlign.Center)

          // 右侧：一体化索引状态/重扫翻页胶囊（在预览左边）+ 预览 + 目录管理
          Row({ space: AppSpace.sm }) {
            IndexStatusPill({
              authorized: this.vm.authorized,
              selectedCount: this.vm.selectedCount,
              scanning: this.vm.scanning,
              calibrating: this.vm.calibrating,
              indexedCount: this.vm.indexedCount,
              onRescan: (): boolean => {
                const ok: boolean = this.vm.rescan();
                if (!ok && this.vm.authorized && this.vm.selectedCount > 0 && !this.vm.scanning) {
                  this.showToast('刷新触发失败，请稍后重试');
                }
                return ok;
              },
              onDoneReveal: () => {
                this.vm.playScanDoneSound();
              },
            })

            // 预览栏开关
            Row({ space: 5 }) {
              SymbolGlyph($r('sys.symbol.eye'))
                .fontSize(15)
                .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                .fontColor(['#3B82F6', '#93C5FD'])
              if (this.windowWidth >= BP_COMPACT) {
                Text('预览')
                  .fontSize(AppText.caption)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(AppColor.textSecondary)
              }
            }
            .height(32)
            .padding({ left: 10, right: 10 })
            .borderRadius(10)
            .accessibilityText('切换预览面板')
            .backgroundColor(AppColor.surface)
            .border({ width: 0.6, color: AppColor.cardBorder })
            .hoverEffect(HoverEffect.Highlight)
            .stateStyles({
              pressed: {
                .backgroundColor(AppColor.fill)
              },
            })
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
                .fontColor(AppColor.textSecondary)
            }
            .height(32)
            .padding({ left: 10, right: 10 })
            .borderRadius(10)
            .accessibilityText('管理索引范围')
            .backgroundColor(AppColor.surface)
            .border({ width: 0.6, color: AppColor.cardBorder })
            .hoverEffect(HoverEffect.Highlight)
            .stateStyles({
              pressed: {
                .backgroundColor(AppColor.fill)
              },
            })
            .onClick(() => {
              this.openDirectory();
            })
          }
          .justifyContent(FlexAlign.End)
        }
        .width('100%')
        .height(56)
        .padding({ right: AppSpace.lg })
        .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
          policy: BlurStyleActivePolicy.ALWAYS_ACTIVE,
        })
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
                onEditScope: () => {
                  this.openDirectory();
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
                onInteract: () => {
                  this.focusWorkspace();
                },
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
            .backgroundColor(AppColor.scrim)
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
      .onAppear(() => {
        if (!this.showScopeSheet) {
          this.focusSearch();
        }
      })
      .onAreaChange((_oldVal: Area, newVal: Area) => {
        this.handleWindowResize(Number(newVal.width));
      })
      .onKeyEvent((event: KeyEvent) => {
        this.handleKeyEvent(event);
      })
  }
}
