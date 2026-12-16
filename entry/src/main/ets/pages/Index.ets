import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { KeyCode } from '@kit.InputKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { EngineStatus } from 'libfilesearch.so';
import {
  LOG_DOMAIN, LOG_TAG, TREEMAP_ANIM_ZOOM_IN, TREEMAP_ANIM_ZOOM_OUT
} from '../common/constants/AppConfig';
import { KIND_ALL, KIND_FOLDER } from '../common/constants/SearchKinds';
import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { scanRootLabel } from '../common/util/FileKindIcon';
import { QueryToken, shouldCollapseTokens, shouldPopTokenOnBackspace } from '../domain/QueryTokens';
import { Breadcrumb, buildBreadcrumbs, parentPathOf } from '../domain/TreemapViewport';
import { DirectoryScopeSheet } from '../components/DirectoryScopeSheet';
import { HelpGuideSheet } from '../components/HelpGuideSheet';
import { IndexStatusPill } from '../components/IndexStatusPill';
import { PreviewPane } from '../components/PreviewPane';
import { ResultList } from '../components/ResultList';
import { SearchFilterBar } from '../components/SearchFilterBar';
import { SearchSidebar } from '../components/SearchSidebar';
import { TreemapCanvas } from '../components/TreemapCanvas';
import { TreemapInspector } from '../components/TreemapInspector';
import { ResultItem } from '../data/model/ResultItem';
import { SearchRepository } from '../data/repository/SearchRepository';
import { FileActionService } from '../data/service/FileActionService';
import { SearchViewModel } from '../viewmodel/SearchViewModel';
import { TreemapViewModel } from '../viewmodel/TreemapViewModel';

const MAIN_SEARCH_ID: string = 'main_search_input';
const WORKSPACE_FOCUS_ID: string = 'workspace_focus_anchor';

interface QuickActionDef {
  key: string;
  label: string;
  shortcut: string;
  icon: Resource;
}

const FOLDER_QUICK_ACTIONS: QuickActionDef[] = [
  { key: 'open', label: '打开', shortcut: 'Enter', icon: $r('sys.symbol.folder') },
  { key: 'copyFile', label: '复制', shortcut: 'Ctrl+C', icon: $r('sys.symbol.doc_text_on_doc_text') },
  { key: 'locate', label: '打开所在目录', shortcut: '', icon: $r('sys.symbol.folder') },
  { key: 'copyPath', label: '复制路径', shortcut: 'Ctrl+Shift+C', icon: $r('sys.symbol.link') },
  { key: 'copyName', label: '复制文件名', shortcut: '', icon: $r('sys.symbol.text_clipboard') },
  { key: 'delete', label: '删除', shortcut: 'Del', icon: $r('sys.symbol.trash') },
];

const FILE_QUICK_ACTIONS: QuickActionDef[] = [
  { key: 'open', label: '打开', shortcut: 'Enter', icon: $r('sys.symbol.arrow_up_right') },
  { key: 'preview', label: '快速预览', shortcut: 'Space', icon: $r('sys.symbol.eye') },
  { key: 'copyFile', label: '复制', shortcut: 'Ctrl+C', icon: $r('sys.symbol.doc_text_on_doc_text') },
  { key: 'locate', label: '打开所在目录', shortcut: '', icon: $r('sys.symbol.folder') },
  { key: 'copyPath', label: '复制路径', shortcut: 'Ctrl+Shift+C', icon: $r('sys.symbol.link') },
  { key: 'copyName', label: '复制文件名', shortcut: '', icon: $r('sys.symbol.text_clipboard') },
  { key: 'delete', label: '删除', shortcut: 'Del', icon: $r('sys.symbol.trash') },
];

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
  @Local treemapVm: TreemapViewModel = new TreemapViewModel();
  /** 0 = 搜索列表，1 = 空间分布。 */
  @Local viewMode: number = 0;
  @Local windowWidth: number = 1080;
  @Local showScopeSheet: boolean = false;
  @Local showHelpSheet: boolean = false;
  @Local scopeInitialSetup: boolean = false;
  @Local scopeCloseToken: number = 0;
  private listScroller: Scroller = new Scroller();
  private searchController: TextInputController = new TextInputController();
  private userToggledPanes: boolean = false;
  @Local searchInputFocused: boolean = false;
  @Local showTokenOverflowPopup: boolean = false;
  @Local searchBarWidth: number = 460;
  @Local showQuickActions: boolean = false;
  @Local quickActionIndex: number = 0;
  @Local pendingDeleteItem: ResultItem | null = null;
  private deletingPaths: Set<string> = new Set<string>();
  private searchCursorStart: number = 0;
  private searchCursorEnd: number = 0;
  private customExtFocused: boolean = false;
  private disposed: boolean = false;
  private authorizing: boolean = false;
  private openingDirectory: boolean = false;
  /** 同一份引擎状态既喂列表也喂空间视图；保存引用以便销毁时精确反注册。 */
  private statusListener: (status: EngineStatus) => void = (status: EngineStatus): void => {
    this.treemapVm.onEngineStatus(status);
  };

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
    this.vm.onStatus(this.statusListener);
    this.initApp();
  }

  onPageShow(): void {
    this.vm.refreshWatchedRoots();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.vm.offStatus(this.statusListener);
    FileActionService.clearActiveKnockShare();
    this.treemapVm.destroy();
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
    // 顶栏左区实际内容最小所需宽度：侧栏按钮 + 闪搜 + 模式胶囊（未授权时再加「未授权」胶囊），
    // 确保搜索框绝不遮挡「搜索列表 / 空间分布」切换胶囊；已授权且展开侧栏时仍与 sidebarWidth() 严丝合缝对齐。
    const pillWidth: number = this.windowWidth >= BP_WIDE ? 132 : 88;
    const unauthExtra: number = (this.vm.initialized && !this.vm.authorized) ? 74 : 0;
    const minNeeded: number = 104 + unauthExtra + pillWidth;
    if (this.vm.showSidebar) {
      return Math.max(this.sidebarWidth(), minNeeded);
    }
    return minNeeded;
  }

  /** 列表 / 空间分布切换：离开空间模式立即停掉重算，回来时以当前尺寸重画。 */
  private switchViewMode(mode: number): void {
    if (this.viewMode === mode) {
      return;
    }
    this.viewMode = mode;
    this.focusWorkspace();
    if (mode === 1) {
      this.treemapVm.onQueryChanged(this.vm.query);
      this.treemapVm.setActive(true);
      this.treemapVm.onWindowWidthChanged(this.windowWidth);
    } else {
      this.treemapVm.setActive(false);
    }
  }

  private treemapRootChanged(path: string): void {
    const currentLength: number = this.treemapVm.currentRootPath.length;
    const animation: number = path.length < currentLength
      ? TREEMAP_ANIM_ZOOM_OUT
      : TREEMAP_ANIM_ZOOM_IN;
    this.treemapVm.setRootPath(path, animation);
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
    this.treemapVm.onWindowWidthChanged(width);
  }

  /**
   * 搜索框前置按键拦截（优先于输入法与 Search 内部处理）：
   * 仅拦截「无任何修饰键」的 ↑/↓ 与 Esc，严格放行 Ctrl/Alt/Shift/Meta(Logo) 一切组合键
   * （如 Ctrl+C/V/A/X/Z、Shift+↑/↓、Ctrl+Space、Logo+↑/↓ 等），避免与系统或编辑快捷键冲突。
   */
  private handleSearchPreImeKey(event: KeyEvent): boolean {
    if (event.type !== KeyType.Down) {
      return false;
    }
    if (this.pendingDeleteItem !== null) {
      return true;
    }
    if (this.showScopeSheet || this.showHelpSheet || this.showQuickActions) {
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

    if (event.keyCode === KeyCode.KEYCODE_DEL
      && shouldPopTokenOnBackspace(
        this.vm.query,
        this.searchCursorStart,
        this.searchCursorEnd,
        this.vm.queryTokens.length
      )) {
      if (this.vm.popLastQueryToken()) {
        return true;
      }
    }

    if (event.keyCode === KeyCode.KEYCODE_DEL
      && this.vm.query.length === 0
      && this.vm.queryTokens.length === 0
      && this.vm.activeRootPath.length > 0) {
      this.vm.clearRootFilter();
      return true;
    }

    if (event.keyCode === KeyCode.KEYCODE_ESCAPE) {
      if (this.vm.query.length > 0) {
        this.vm.onQueryChanged('');
      } else if (this.vm.queryTokens.length > 0) {
        this.vm.clearQueryTokens();
      } else if (this.vm.activeRootPath.length > 0) {
        this.vm.clearRootFilter();
      } else {
        this.focusWorkspace();
      }
      return true;
    }

    return false;
  }

  /**
   * 空间分布模式的单键操作。调用方已保证：无 Ctrl/Alt/Meta/Shift、输入框未聚焦、半模态未打开。
   * Meta 只查 event.metaKey，绝不调用 getModifierKeyState('Meta')（会抛 401）。
   */
  private handleTreemapKey(event: KeyEvent): boolean {
    const vm: TreemapViewModel = this.treemapVm;
    if (event.keyCode === KeyCode.KEYCODE_DEL) {
      this.treemapRootChanged(parentPathOf(vm.currentRootPath, this.vm.scanRoots));
      return true;
    }
    if (event.keyCode === KeyCode.KEYCODE_ENTER || event.keyCode === KeyCode.KEYCODE_NUMPAD_ENTER) {
      vm.requestOpenSelected();
      return true;
    }
    if (event.keyCode === KeyCode.KEYCODE_SPACE) {
      vm.requestPreviewSelected();
      return true;
    }
    if (event.keyCode === KeyCode.KEYCODE_0 || event.keyCode === KeyCode.KEYCODE_NUMPAD_0) {
      vm.requestZoomReset();
      return true;
    }
    if (event.keyCode === KeyCode.KEYCODE_ESCAPE) {
      if (vm.zoomScale > 1.03) {
        vm.requestZoomReset();
      } else {
        vm.onCategoryChanged(KIND_ALL);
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

    // 删除确认弹窗为严格模态：拦截一切按键，仅允许 Esc 取消或 Enter 确认。
    if (this.pendingDeleteItem !== null) {
      if (noModifier && event.keyCode === KeyCode.KEYCODE_ESCAPE) {
        this.dismissDeletePopup();
      } else if (noModifier && (event.keyCode === KeyCode.KEYCODE_ENTER || event.keyCode === KeyCode.KEYCODE_NUMPAD_ENTER)) {
        this.confirmPendingDelete();
      }
      event.stopPropagation();
      return;
    }

    // 快捷动作面板打开时，接管 Esc / ↑ / ↓ / Enter / Ctrl+K。
    if (this.showQuickActions) {
      const actions: QuickActionDef[] = this.currentQuickActions();
      const actionCount: number = actions.length;
      if ((noModifier && event.keyCode === KeyCode.KEYCODE_ESCAPE)
        || (ctrlPressed && !shiftPressed && event.keyCode === KeyCode.KEYCODE_K)) {
        this.showQuickActions = false;
        event.stopPropagation();
      } else if (noModifier && event.keyCode === KeyCode.KEYCODE_DPAD_DOWN && actionCount > 0) {
        this.quickActionIndex = (this.quickActionIndex + 1) % actionCount;
        event.stopPropagation();
      } else if (noModifier && event.keyCode === KeyCode.KEYCODE_DPAD_UP && actionCount > 0) {
        this.quickActionIndex = (this.quickActionIndex + actionCount - 1) % actionCount;
        event.stopPropagation();
      } else if (noModifier && (event.keyCode === KeyCode.KEYCODE_ENTER || event.keyCode === KeyCode.KEYCODE_NUMPAD_ENTER)) {
        this.runQuickAction(this.quickActionIndex);
        event.stopPropagation();
      }
      return;
    }

    // 右侧使用指南抽屉打开时，仅无修饰键 Esc 关闭。
    if (this.showHelpSheet) {
      if (noModifier && event.keyCode === KeyCode.KEYCODE_ESCAPE) {
        this.closeHelpSheet();
        event.stopPropagation();
      }
      return;
    }

    // 右侧半模态打开时，仅无修饰键 Esc 触发安全关闭，其余快捷键不穿透到主列表。
    if (this.showScopeSheet) {
      if (noModifier && event.keyCode === KeyCode.KEYCODE_ESCAPE) {
        this.requestCloseScopeSheet();
        event.stopPropagation();
      }
      return;
    }

    if (ctrlPressed && !shiftPressed && event.keyCode === KeyCode.KEYCODE_K && this.viewMode === 0) {
      if (this.vm.selectedItem !== null) {
        this.quickActionIndex = 0;
        this.showQuickActions = true;
        this.focusWorkspace();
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

    if (ctrlPressed && !shiftPressed && event.keyCode === KeyCode.KEYCODE_C
      && !this.searchInputFocused && !this.customExtFocused && this.viewMode === 0) {
      const target: ResultItem | null = this.vm.selectedItem;
      if (target !== null) {
        this.copySelectedFileByKey(target);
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

    // 空间模式接管无修饰单键；输入框聚焦时不抢，Esc 仍走下面的「清空搜索词」分支。
    if (this.viewMode === 1 && !this.searchInputFocused && !this.customExtFocused) {
      if (this.handleTreemapKey(event)) {
        event.stopPropagation();
      }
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
      if (this.vm.queryTokens.length > 0) {
        this.vm.clearQueryTokens();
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

    // 非文本输入态（焦点位于工作台锚点或结果列表）时，承接无修饰键 Enter 打开与 Space 快速预览。
    if ((event.keyCode === KeyCode.KEYCODE_ENTER || event.keyCode === KeyCode.KEYCODE_NUMPAD_ENTER)
      && !this.searchInputFocused && !this.customExtFocused) {
      if (this.vm.similarFocused) {
        this.vm.toggleSimilarSection();
        event.stopPropagation();
        return;
      }
      if (this.openCurrentSelection()) {
        event.stopPropagation();
      }
      return;
    }

    if (event.keyCode === KeyCode.KEYCODE_SPACE
      && !this.searchInputFocused && !this.customExtFocused) {
      if (this.vm.similarFocused) {
        this.vm.toggleSimilarSection();
        event.stopPropagation();
        return;
      }
      const target: ResultItem | null = this.vm.selectedItem;
      if (target !== null && (target.hit.kind & KIND_FOLDER) === 0) {
        this.previewSelectedByKey(target);
        event.stopPropagation();
      }
      return;
    }

    if (event.keyCode === KeyCode.KEYCODE_FORWARD_DEL
      && !this.searchInputFocused && !this.customExtFocused && this.viewMode === 0) {
      const target: ResultItem | null = this.vm.selectedItem;
      if (target !== null) {
        this.requestDeleteItem(target);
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

  private async copySelectedFileByKey(item: ResultItem): Promise<void> {
    const msg: string = await FileActionService.copyFileWithMessage(item.path, item.isFolder, item.failed);
    this.showToast(msg);
  }

  private requestDeleteItem(item: ResultItem): void {
    if (this.deletingPaths.has(item.path)) {
      return;
    }
    this.showQuickActions = false;
    this.focusWorkspace();
    this.getUIContext().animateTo({ duration: 180, curve: Curve.Friction }, () => {
      this.pendingDeleteItem = item;
    });
  }

  private dismissDeletePopup(): void {
    this.getUIContext().animateTo({ duration: 150, curve: Curve.EaseOut }, () => {
      this.pendingDeleteItem = null;
    });
  }

  private async reauthorizeForWrite(): Promise<void> {
    if (this.authorizing) {
      return;
    }
    this.authorizing = true;
    try {
      const ok: boolean = await this.vm.authorizeRoot();
      if (!this.disposed && ok) {
        this.showToast('写入权限已更新，请重新删除');
      }
    } finally {
      this.authorizing = false;
    }
  }

  private async confirmPendingDelete(): Promise<void> {
    const target: ResultItem | null = this.pendingDeleteItem;
    if (target === null || this.deletingPaths.has(target.path)) {
      return;
    }
    // 立即以柔和缩放淡出动效关闭弹窗（不展示「处理中」），后台异步执行回收站移入与增量索引清理。
    this.deletingPaths.add(target.path);
    this.getUIContext().animateTo({ duration: 160, curve: Curve.EaseOut }, () => {
      this.pendingDeleteItem = null;
    });
    try {
      const res = await FileActionService.moveToTrash(target.path);
      if (this.disposed) {
        return;
      }
      if (res === 'ok') {
        this.vm.removeDeletedItem(target.path, target.isFolder);
        if (this.viewMode === 1) {
          this.treemapVm.onEngineStatus(SearchRepository.status());
        }
        this.showToast('已移至回收站');
      } else if (res === 'not_found') {
        this.vm.removeDeletedItem(target.path, target.isFolder);
        if (this.viewMode === 1) {
          this.treemapVm.onEngineStatus(SearchRepository.status());
        }
        this.showToast('文件已不存在，已从索引移除');
      } else if (res === 'no_permission') {
        this.showToast('需要写入权限，请重新授权个人目录');
        this.reauthorizeForWrite();
      } else if (res === 'unsupported') {
        this.showToast('当前设备暂不支持移至回收站');
      } else {
        this.showToast('移至回收站失败');
      }
    } finally {
      this.deletingPaths.delete(target.path);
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

  private currentQuickActions(): QuickActionDef[] {
    const target: ResultItem | null = this.vm.selectedItem;
    if (target === null) {
      return [];
    }
    return (target.hit.kind & KIND_FOLDER) !== 0 ? FOLDER_QUICK_ACTIONS : FILE_QUICK_ACTIONS;
  }

  private async runQuickAction(index: number): Promise<void> {
    const target: ResultItem | null = this.vm.selectedItem;
    const actions: QuickActionDef[] = this.currentQuickActions();
    this.showQuickActions = false;
    if (target === null || actions.length === 0) {
      return;
    }
    const isFolder: boolean = (target.hit.kind & KIND_FOLDER) !== 0;
    const actionKey: string = (actions[index] ?? actions[0]).key;
    if (actionKey === 'open') {
      this.openSelectedByKey(target);
      return;
    }
    if (actionKey === 'preview') {
      this.previewSelectedByKey(target);
      return;
    }
    if (actionKey === 'locate') {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
      if (context !== undefined) {
        const ok: boolean = await FileActionService.locateParent(context, target.path, isFolder);
        if (!ok) {
          this.showToast('打开所在目录失败');
        }
      }
      return;
    }
    if (actionKey === 'copyFile') {
      this.copySelectedFileByKey(target);
      return;
    }
    if (actionKey === 'copyPath') {
      this.copySelectedPathByKey(target);
      return;
    }
    if (actionKey === 'copyName') {
      const ok: boolean = await FileActionService.copyPath(target.hit.name);
      this.showToast(ok ? '已复制文件名' : '复制文件名失败');
      return;
    }
    if (actionKey === 'delete') {
      this.requestDeleteItem(target);
    }
  }

  @Builder
  private quickActionRow(label: string, shortcut: string, icon: Resource, idx: number) {
    Row({ space: 10 }) {
      SymbolGlyph(icon)
        .fontSize(15)
        .fontColor([this.quickActionIndex === idx ? AppColor.iconPrimary : AppColor.iconSecondary])
      Text(label)
        .fontSize(AppText.body)
        .fontWeight(this.quickActionIndex === idx ? FontWeight.Medium : FontWeight.Regular)
        .fontColor(this.quickActionIndex === idx ? AppColor.textPrimary : AppColor.textSecondary)
        .layoutWeight(1)
      if (shortcut.length > 0) {
        Text(shortcut)
          .fontSize(AppText.micro)
          .fontColor(AppColor.textTertiary)
      }
    }
    .width('100%')
    .height(36)
    .padding({ left: 12, right: 12 })
    .borderRadius(8)
    .backgroundColor(this.quickActionIndex === idx ? AppColor.rowSelected : Color.Transparent)
    .hoverEffect(HoverEffect.Highlight)
    .onHover((isHover: boolean) => {
      if (isHover) {
        this.quickActionIndex = idx;
      }
    })
    .onClick(() => {
      this.runQuickAction(idx);
    })
  }

  @Builder
  private quickActionsOverlay() {
    if (this.showQuickActions && this.vm.selectedItem !== null) {
      Stack({ alignContent: Alignment.Center }) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor(AppColor.scrim)
          .onClick(() => {
            this.showQuickActions = false;
          })

        Column({ space: 4 }) {
          Row({ space: 8 }) {
            Text(this.vm.selectedItem.hit.name)
              .fontSize(AppText.caption)
              .fontWeight(FontWeight.Medium)
              .fontColor(AppColor.textPrimary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
            Text('Ctrl+K')
              .fontSize(AppText.micro)
              .fontColor(AppColor.textTertiary)
          }
          .width('100%')
          .padding({ left: 12, right: 12, top: 6, bottom: 8 })

          Divider().color(AppColor.divider).strokeWidth(0.5)

          ForEach(this.currentQuickActions(), (act: QuickActionDef, idx: number) => {
            this.quickActionRow(act.label, act.shortcut, act.icon, idx)
          }, (act: QuickActionDef): string => act.key)
        }
        .width(320)
        .padding({ left: 8, right: 8, top: 8, bottom: 8 })
        .borderRadius(14)
        .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK, {
          policy: BlurStyleActivePolicy.ALWAYS_ACTIVE,
        })
        .border({ width: 0.6, color: AppColor.glassBorder })
        .shadow({ radius: 28, color: '#22000000', offsetX: 0, offsetY: 10 })
      }
      .width('100%')
      .height('100%')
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

  private openHelpSheet(): void {
    this.focusWorkspace();
    this.getUIContext().animateTo({ duration: 240, curve: Curve.Friction }, () => {
      this.showHelpSheet = true;
    });
  }

  private closeHelpSheet(): void {
    this.getUIContext().animateTo({ duration: 220, curve: Curve.Friction }, () => {
      this.showHelpSheet = false;
    });
  }

  private trySyntaxFromGuide(sample: string): void {
    this.closeHelpSheet();
    if (this.viewMode !== 0) {
      this.switchViewMode(0);
    }
    this.vm.onQueryChanged(sample);
    this.focusSearch();
  }

  private modeSegWidth(): number {
    return this.windowWidth >= BP_WIDE ? 64 : 44;
  }

  /** 顶栏左侧 macOS 风格滑动分段开关：通透浅底 + 悬浮白色胶囊滑块平滑左右移动。 */
  @Builder
  private modeSwitch() {
    Stack({ alignContent: Alignment.Start }) {
      // 底层滑动胶囊滑块
      Row()
        .width(this.modeSegWidth())
        .height(28)
        .borderRadius(AppRadius.pill)
        .backgroundColor(AppColor.surface)
        .border({ width: 0.5, color: AppColor.cardBorder })
        .shadow({ radius: 6, color: '#14000000', offsetX: 0, offsetY: 1 })
        .translate({ x: this.viewMode === 1 ? this.modeSegWidth() : 0 })
        .animation({ duration: 240, curve: Curve.Friction })

      // 前景两个等宽点击项
      Row() {
        Row() {
          Text(this.windowWidth >= BP_WIDE ? '搜索列表' : '列表')
            .fontSize(AppText.micro)
            .fontWeight(this.viewMode === 0 ? FontWeight.Medium : FontWeight.Regular)
            .fontColor(this.viewMode === 0 ? AppColor.textPrimary : AppColor.textSecondary)
            .maxLines(1)
            .animation({ duration: 180, curve: Curve.EaseOut })
        }
        .width(this.modeSegWidth())
        .height(28)
        .justifyContent(FlexAlign.Center)
        .borderRadius(AppRadius.pill)
        .onClick(() => {
          this.switchViewMode(0);
        })

        Row() {
          Text(this.windowWidth >= BP_WIDE ? '空间分布' : '空间')
            .fontSize(AppText.micro)
            .fontWeight(this.viewMode === 1 ? FontWeight.Medium : FontWeight.Regular)
            .fontColor(this.viewMode === 1 ? AppColor.textPrimary : AppColor.textSecondary)
            .maxLines(1)
            .animation({ duration: 180, curve: Curve.EaseOut })
        }
        .width(this.modeSegWidth())
        .height(28)
        .justifyContent(FlexAlign.Center)
        .borderRadius(AppRadius.pill)
        .onClick(() => {
          this.switchViewMode(1);
        })
      }
    }
    .height(32)
    .padding(2)
    .borderRadius(AppRadius.pill)
    .backgroundColor(AppColor.subtleSurface)
    .border({ width: 0.6, color: AppColor.cardBorder })
  }

  @Builder
  private sidebarPane(treemap: boolean) {
    if (this.vm.showSidebar) {
      Column() {
        SearchSidebar({
          vm: this.vm,
          sidebarWidth: this.sidebarWidth(),
          treemapMode: treemap,
          treemapMask: this.treemapVm.categoryMask,
          treemapRoot: this.treemapVm.currentRootPath,
          onInteract: () => {
            this.focusWorkspace();
          },
          onEditScope: () => {
            this.openDirectory();
          },
          onTreemapCategory: (mask: number) => {
            if (this.treemapVm.categoryMask !== mask) {
              this.treemapVm.onCategoryChanged(mask);
            }
            this.focusWorkspace();
          },
          onTreemapRoot: (path: string) => {
            this.treemapRootChanged(path);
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
  }

  @Builder
  private treemapToolbar() {
    Row({ space: AppSpace.sm }) {
      Scroll() {
        Row({ space: 2 }) {
          ForEach(
            buildBreadcrumbs(this.treemapVm.currentRootPath, this.vm.scanRoots),
            (crumb: Breadcrumb, idx: number) => {
              Row({ space: 2 }) {
                if (idx > 0) {
                  Text('›')
                    .fontSize(AppText.caption)
                    .fontColor(AppColor.textTertiary)
                    .padding({ left: 2, right: 2 })
                }
                Text(crumb.name)
                  .fontSize(AppText.caption)
                  .fontWeight(
                    crumb.path === this.treemapVm.currentRootPath
                      ? FontWeight.Medium
                      : FontWeight.Regular
                  )
                  .fontColor(
                    crumb.path === this.treemapVm.currentRootPath
                      ? AppColor.textPrimary
                      : AppColor.textSecondary
                  )
                  .maxLines(1)
                  .padding({ left: 6, right: 6, top: 4, bottom: 4 })
                  .borderRadius(AppRadius.pill)
                  .backgroundColor(
                    crumb.path === this.treemapVm.currentRootPath
                      ? AppColor.rowSelected
                      : Color.Transparent
                  )
                  .border({
                    width: crumb.path === this.treemapVm.currentRootPath ? 0.5 : 0,
                    color: AppColor.glassBorder,
                  })
                  .onClick(() => {
                    this.treemapRootChanged(crumb.path);
                  })
              }
              .alignItems(VerticalAlign.Center)
            },
            (crumb: Breadcrumb): string => crumb.path
          )
        }
      }
      .scrollBar(BarState.Off)
      .layoutWeight(1)
      .align(Alignment.Start)

      // 放大态才出现：动态值直接写在 Text 内，不能当 @Builder 参数传（V2 值传递不会刷新）。
      if (this.treemapVm.zoomScale > 1.03) {
        Row() {
          Text(`${this.treemapVm.zoomScale.toFixed(1)}× 重置`)
            .fontSize(AppText.micro)
            .fontColor(AppColor.textEmphasize)
            .maxLines(1)
        }
        .height(28)
        .padding({ left: 10, right: 10 })
        .borderRadius(AppRadius.pill)
        .backgroundColor(AppColor.select)
        .border({ width: 0.6, color: AppColor.selectBorder })
        .accessibilityText('重置缩放')
        .onClick(() => {
          this.treemapVm.requestZoomReset();
        })
      }

      Row() {
        Text(this.treemapVm.metric === 0 ? '按体积' : '按文件数')
          .fontSize(AppText.micro)
          .fontColor(AppColor.textSecondary)
          .maxLines(1)
      }
      .height(28)
      .padding({ left: 10, right: 10 })
      .borderRadius(AppRadius.pill)
      .backgroundColor(AppColor.surface)
      .border({ width: 0.6, color: AppColor.cardBorder })
      .onClick(() => {
        this.treemapVm.setMetric(this.treemapVm.metric === 0 ? 1 : 0);
      })

      Row({ space: 2 }) {
        Row() {
          Text('−')
            .fontSize(AppText.caption)
            .fontColor(this.treemapVm.maxDepth > 1 ? AppColor.textPrimary : AppColor.textTertiary)
        }
        .width(22)
        .height(24)
        .borderRadius(AppRadius.pill)
        .justifyContent(FlexAlign.Center)
        .enabled(this.treemapVm.maxDepth > 1)
        .onClick(() => {
          this.treemapVm.setMaxDepth(this.treemapVm.maxDepth - 1);
        })

        Text(`层级 ${this.treemapVm.maxDepth}`)
          .fontSize(AppText.micro)
          .fontColor(AppColor.textSecondary)
          .maxLines(1)
          .padding({ left: 3, right: 3 })

        Row() {
          Text('+')
            .fontSize(AppText.caption)
            .fontColor(this.treemapVm.maxDepth < 6 ? AppColor.textPrimary : AppColor.textTertiary)
        }
        .width(22)
        .height(24)
        .borderRadius(AppRadius.pill)
        .justifyContent(FlexAlign.Center)
        .enabled(this.treemapVm.maxDepth < 6)
        .onClick(() => {
          this.treemapVm.setMaxDepth(this.treemapVm.maxDepth + 1);
        })
      }
      .height(28)
      .padding({ left: 3, right: 3 })
      .borderRadius(AppRadius.pill)
      .backgroundColor(AppColor.surface)
      .border({ width: 0.6, color: AppColor.cardBorder })
    }
    .width('100%')
    .height(36)
  }

  /** 空间分布工作区：侧栏 + （面包屑/Canvas）+ 可折叠详情栏。 */
  @Builder
  private treemapWorkspace() {
    Row() {
      this.sidebarPane(true)

      Column({ space: AppSpace.sm }) {
        this.treemapToolbar()
        Stack() {
          TreemapCanvas({
            vm: this.treemapVm,
            paintToken: this.treemapVm.paintToken,
            animationToken: this.treemapVm.animationToken,
            animationKind: this.treemapVm.animationKind,
            drillSourceRect: this.treemapVm.drillSourceRect,
            zoomResetToken: this.treemapVm.zoomResetToken,
            actionToken: this.treemapVm.actionToken,
            actionKind: this.treemapVm.actionKind,
            indexedRoots: this.vm.scanRoots,
            onInteract: () => {
              this.focusWorkspace();
            },
          })
        }
        .width('100%')
        .layoutWeight(1)
      }
      .layoutWeight(1)
      .height('100%')
      .padding(AppSpace.md)

      if (this.treemapVm.inspectorVisible) {
        Column() {
          TreemapInspector({
            vm: this.treemapVm,
            onInteract: () => {
              this.focusWorkspace();
            },
            onToggle: () => {
              this.treemapVm.toggleInspector();
            },
          })
        }
        .height('100%')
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

  build() {
    Stack({ alignContent: Alignment.End }) {
      // 1×1 极低透明且不拦截点击的焦点承接锚点（非零尺寸 + 非零透明度，确保 ArkUI requestFocus 稳定成功）
      Row()
        .id(WORKSPACE_FOCUS_ID)
        .width(1)
        .height(1)
        .opacity(0.01)
        .hitTestBehavior(HitTestMode.None)
        .focusable(true)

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
            .borderRadius(9)
            .accessibilityText('切换侧边栏')
            .backgroundColor(Color.Transparent)
            .hoverEffect(HoverEffect.Highlight)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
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

            this.modeSwitch()
          }
          .width(this.topbarLeftWidth())
          .height('100%')
          .padding({ left: AppSpace.md, right: AppSpace.sm })
          .justifyContent(FlexAlign.Start)
          .alignItems(VerticalAlign.Center)

          // 中间：统一视觉外框搜索栏（左放大镜 + 内联条件 Token 胶囊 + 无边框 TextInput + 清除按钮）
          Row() {
            Row({ space: 6 }) {
              SymbolGlyph($r('sys.symbol.magnifyingglass'))
                .fontSize(15)
                .fontColor([AppColor.iconSecondary])
                .flexShrink(0)

              if (this.viewMode === 0 && this.vm.activeRootPath.length > 0) {
                Row({ space: 4 }) {
                  SymbolGlyph($r('sys.symbol.folder'))
                    .fontSize(11)
                    .fontColor([AppColor.folderPrimary])
                  Text(`目录: ${scanRootLabel(this.vm.activeRootPath)}`)
                    .fontSize(11)
                    .fontColor(AppColor.textPrimary)
                    .fontWeight(FontWeight.Medium)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .constraintSize({ maxWidth: 112 })
                  Stack() {
                    SymbolGlyph($r('sys.symbol.xmark'))
                      .fontSize(10)
                      .fontColor([AppColor.iconSecondary])
                  }
                  .width(18)
                  .height(18)
                  .borderRadius(9)
                  .hoverEffect(HoverEffect.Highlight)
                  .accessibilityText('清除目录范围筛选')
                  .onClick(() => {
                    this.vm.clearRootFilter();
                  })
                }
                .height(24)
                .padding({ left: 8, right: 3 })
                .borderRadius(12)
                .backgroundColor(AppColor.rowSelected)
                .border({ width: 0.5, color: AppColor.glassBorder })
                .flexShrink(0)
              }

              if (this.vm.queryTokens.length > 0) {
                if (shouldCollapseTokens(this.vm.queryTokens, this.searchBarWidth, 140)) {
                  Row({ space: 2 }) {
                    Text(`${this.vm.queryTokens.length} 个条件`)
                      .fontSize(11)
                      .fontColor(AppColor.textPrimary)
                      .fontWeight(FontWeight.Medium)
                      .padding({ left: 8, right: 2, top: 4, bottom: 4 })
                      .onHover((isHover: boolean) => {
                        this.showTokenOverflowPopup = isHover;
                      })
                      .onClick(() => {
                        this.showTokenOverflowPopup = !this.showTokenOverflowPopup;
                      })
                      .bindPopup(this.showTokenOverflowPopup, {
                        message: this.vm.queryTokens.map((t: QueryToken): string => t.label).join(' · '),
                        placement: Placement.Bottom,
                        enableArrow: true,
                        focusable: false,
                        mask: false,
                        autoCancel: true,
                        onStateChange: (e) => {
                          if (!e.isVisible) {
                            this.showTokenOverflowPopup = false;
                          }
                        },
                      })
                    Stack() {
                      SymbolGlyph($r('sys.symbol.xmark'))
                        .fontSize(10)
                        .fontColor([AppColor.iconSecondary])
                    }
                    .width(20)
                    .height(20)
                    .borderRadius(10)
                    .hoverEffect(HoverEffect.Highlight)
                    .accessibilityText('清除全部筛选条件')
                    .onClick(() => {
                      this.showTokenOverflowPopup = false;
                      this.vm.clearQueryTokens();
                    })
                  }
                  .height(24)
                  .padding({ right: 3 })
                  .borderRadius(12)
                  .backgroundColor(AppColor.rowSelected)
                  .border({ width: 0.5, color: AppColor.glassBorder })
                  .flexShrink(0)
                } else {
                  Row({ space: 4 }) {
                    ForEach(this.vm.queryTokens, (tok: QueryToken) => {
                      Row({ space: 4 }) {
                        Text(tok.label)
                          .fontSize(11)
                          .fontColor(AppColor.textPrimary)
                          .fontWeight(FontWeight.Medium)
                          .maxLines(1)
                        SymbolGlyph($r('sys.symbol.xmark'))
                          .fontSize(10)
                          .fontColor([AppColor.iconSecondary])
                      }
                      .height(24)
                      .padding({ left: 8, right: 6 })
                      .borderRadius(12)
                      .backgroundColor(AppColor.rowSelected)
                      .border({ width: 0.5, color: AppColor.glassBorder })
                      .hoverEffect(HoverEffect.Highlight)
                      .onClick(() => {
                        this.vm.removeQueryToken(tok.id);
                      })
                    }, (tok: QueryToken): string => tok.id)
                  }
                  .flexShrink(0)
                }
              }

              TextInput({
                text: this.vm.query,
                placeholder: this.viewMode === 1
                  ? '在空间分布中筛选…'
                  : '搜索文件名、拼音或目录…',
                controller: this.searchController,
              })
                .id(MAIN_SEARCH_ID)
                .layoutWeight(1)
                .height('100%')
                .padding({ left: 2, right: 2 })
                .backgroundColor(Color.Transparent)
                .placeholderColor(AppColor.textTertiary)
                .placeholderFont({ size: AppText.body })
                .fontSize(AppText.body)
                .fontColor(AppColor.textPrimary)
                .copyOption(CopyOptions.LocalDevice)
                .onFocus(() => {
                  this.searchInputFocused = true;
                  this.vm.refreshWatchedRoots();
                })
                .onBlur(() => {
                  this.searchInputFocused = false;
                  this.vm.setComposingIme(false);
                })
                .onWillInsert((info: InsertValue): boolean => {
                  this.vm.setComposingIme(false);
                  return info.insertValue.length >= 0;
                })
                .onTextSelectionChange((selectionStart: number, selectionEnd: number) => {
                  this.searchCursorStart = selectionStart;
                  this.searchCursorEnd = selectionEnd;
                })
                .onChange((value: string, previewText?: PreviewText) => {
                  const composing: boolean = previewText !== undefined && previewText.value.length > 0;
                  this.vm.setComposingIme(composing);
                  this.vm.onQueryChanged(value);
                  this.treemapVm.onQueryChanged(value);
                })
                .onSubmit(() => {
                  if (this.viewMode === 1) {
                    this.focusWorkspace();
                  } else {
                    this.openCurrentSelection();
                  }
                })
                .onKeyPreIme((event: KeyEvent): boolean => this.handleSearchPreImeKey(event))

              if (this.vm.query.length > 0 || this.vm.queryTokens.length > 0) {
                SymbolGlyph($r('sys.symbol.xmark_circle_fill'))
                  .fontSize(15)
                  .fontColor([AppColor.iconSecondary])
                  .flexShrink(0)
                  .onClick(() => {
                    this.vm.onQueryChanged('');
                    this.vm.clearQueryTokens();
                    this.treemapVm.onQueryChanged('');
                  })
              }
            }
            .width('100%')
            .constraintSize({ maxWidth: this.searchMaxWidth() })
            .height(38)
            .onAreaChange((_oldArea: Area, newArea: Area) => {
              const w: number = Number(newArea.width);
              if (w > 0 && Math.abs(w - this.searchBarWidth) >= 2) {
                this.searchBarWidth = w;
              }
            })
            .padding({ left: 12, right: 10 })
            .borderRadius(AppRadius.search)
            .backgroundColor(AppColor.surface)
            .border({
              width: this.searchInputFocused ? 1.2 : 0.6,
              color: this.searchInputFocused ? AppColor.brand : AppColor.cardBorder,
            })
            .alignItems(VerticalAlign.Center)
          }
          .layoutWeight(1)
          .padding({ left: AppSpace.md, right: AppSpace.md })
          .justifyContent(FlexAlign.Start)
          .alignItems(VerticalAlign.Center)

          // 右侧：一体化索引状态/重扫翻页胶囊（在预览左边）+ 预览 + 目录管理
          Row({ space: AppSpace.sm }) {
            if (this.viewMode === 1) {
              Row({ space: 5 }) {
                SymbolGlyph($r('sys.symbol.chevron_left'))
                  .fontSize(14)
                  .fontColor([AppColor.iconSecondary])
                if (this.windowWidth >= BP_COMPACT) {
                  Text('详情')
                    .fontSize(AppText.caption)
                    .fontColor(AppColor.textSecondary)
                }
              }
              .height(32)
              .padding({ left: 10, right: 10 })
              .borderRadius(9)
              .accessibilityText('切换空间分布详情栏')
              .backgroundColor(Color.Transparent)
              .hoverEffect(HoverEffect.Highlight)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
              .onClick(() => {
                this.treemapVm.toggleInspector();
              })
            }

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

            // 右侧详情栏开关
            Row({ space: 5 }) {
              SymbolGlyph($r('sys.symbol.info_circle'))
                .fontSize(15)
                .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                .fontColor(['#6366F1', '#A5B4FC'])
                .symbolEffect(
                  new ScaleSymbolEffect(EffectScope.WHOLE, EffectDirection.UP),
                  this.vm.showPreview
                )
              if (this.windowWidth >= BP_COMPACT) {
                Text('详情')
                  .fontSize(AppText.caption)
                  .fontWeight(this.vm.showPreview ? FontWeight.Medium : FontWeight.Regular)
                  .fontColor(this.vm.showPreview ? AppColor.textPrimary : AppColor.textSecondary)
              }
            }
            .height(32)
            .padding({ left: 10, right: 10 })
            .borderRadius(9)
            .accessibilityText('切换详情面板')
            .backgroundColor(this.vm.showPreview ? AppColor.rowSelected : Color.Transparent)
            .hoverEffect(HoverEffect.Highlight)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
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
                .fontWeight(this.showScopeSheet ? FontWeight.Medium : FontWeight.Regular)
                .fontColor(this.showScopeSheet ? AppColor.textPrimary : AppColor.textSecondary)
            }
            .height(32)
            .padding({ left: 10, right: 10 })
            .borderRadius(9)
            .accessibilityText('管理索引范围')
            .backgroundColor(this.showScopeSheet ? AppColor.rowSelected : Color.Transparent)
            .hoverEffect(HoverEffect.Highlight)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
            .onClick(() => {
              this.openDirectory();
            })

            // 使用指南与进阶语法入口
            Stack() {
              SymbolGlyph($r('sys.symbol.questionmark_circle'))
                .fontSize(15)
                .fontColor([this.showHelpSheet ? AppColor.iconPrimary : AppColor.iconSecondary])
            }
            .width(32)
            .height(32)
            .borderRadius(9)
            .accessibilityText('使用指南与搜索技巧')
            .backgroundColor(this.showHelpSheet ? AppColor.rowSelected : Color.Transparent)
            .hoverEffect(HoverEffect.Highlight)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
            .onClick(() => {
              if (this.showHelpSheet) {
                this.closeHelpSheet();
              } else {
                this.openHelpSheet();
              }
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

        // 主体工作区：列表三栏与空间分布三栏互斥，模式切换不互相污染状态。
        if (this.viewMode === 1) {
          this.treemapWorkspace()
        } else {
          Row() {
            this.sidebarPane(false)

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
                onRequestDelete: (target: ResultItem) => {
                  this.requestDeleteItem(target);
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
                  onRequestDelete: (target: ResultItem) => {
                    this.requestDeleteItem(target);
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

        // 右侧滑出式「使用指南」抽屉
        if (this.showHelpSheet) {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor(AppColor.scrim)
            .transition(
              TransitionEffect.OPACITY
                .animation({ duration: 220, curve: Curve.EaseOut })
            )
            .onClick(() => {
              this.closeHelpSheet();
            })

          Column() {
            HelpGuideSheet({
              sheetWidth: Math.min(480, Math.max(380, Math.round(this.windowWidth * 0.42))),
              onClose: () => {
                this.closeHelpSheet();
              },
              onTrySyntax: (sample: string) => {
                this.trySyntaxFromGuide(sample);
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

        this.quickActionsOverlay()

        // 鸿蒙经典毛玻璃模态确认弹窗：严格阻断其他界面交互，确认后立即动效消隐
        if (this.pendingDeleteItem !== null) {
          Stack({ alignContent: Alignment.Center }) {
            Column()
              .width('100%')
              .height('100%')
              .backgroundColor('rgba(15, 23, 42, 0.16)')
              .transition(
                TransitionEffect.OPACITY
                  .animation({ duration: 160, curve: Curve.EaseOut })
              )
              .onClick(() => {
                // 模态阻断底层点击，仅允许通过弹窗按钮或 Esc 操作
              })

            Column() {
              Column({ space: 8 }) {
                Text('移至回收站')
                  .fontSize(17)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(AppColor.textPrimary)
                  .textAlign(TextAlign.Center)
                  .width('100%')

                Text(`确定将「${this.pendingDeleteItem.hit.name}」移至回收站吗？`)
                  .fontSize(AppText.body)
                  .fontColor(AppColor.textSecondary)
                  .lineHeight(21)
                  .textAlign(TextAlign.Center)
                  .maxLines(3)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .width('100%')
              }
              .width('100%')
              .padding({ left: 24, right: 24, top: 22, bottom: 20 })

              Row({ space: 10 }) {
                Row() {
                  Text('取消')
                    .fontSize(AppText.body)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(AppColor.textPrimary)
                }
                .layoutWeight(1)
                .height(38)
                .borderRadius(AppRadius.pill)
                .justifyContent(FlexAlign.Center)
                .backgroundColor(AppColor.rowSelected)
                .border({ width: 0.5, color: AppColor.glassBorder })
                .hoverEffect(HoverEffect.Highlight)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                .onClick(() => {
                  this.dismissDeletePopup();
                })

                Row() {
                  Text('确认')
                    .fontSize(AppText.body)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(AppColor.textOnBrand)
                }
                .layoutWeight(1)
                .height(38)
                .borderRadius(AppRadius.pill)
                .justifyContent(FlexAlign.Center)
                .backgroundColor(AppColor.alert)
                .hoverEffect(HoverEffect.Highlight)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                .onClick(() => {
                  this.confirmPendingDelete();
                })
              }
              .width('100%')
              .padding({ left: 16, right: 16, bottom: 16 })
            }
            .width(328)
            .borderRadius(20)
            .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK, {
              policy: BlurStyleActivePolicy.ALWAYS_ACTIVE,
            })
            .border({ width: 0.6, color: AppColor.glassBorder })
            .shadow({ radius: 32, color: 'rgba(15, 23, 42, 0.18)', offsetX: 0, offsetY: 12 })
            .transition(
              TransitionEffect.OPACITY
                .combine(TransitionEffect.scale({ x: 0.92, y: 0.92 }))
                .animation({ duration: 180, curve: Curve.Friction })
            )
          }
          .width('100%')
          .height('100%')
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
