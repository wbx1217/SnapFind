import { common } from '@kit.AbilityKit';
import { AdvancedDialogV2Button, AlertDialogV2 } from '@kit.ArkUI';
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
import { HandoffPayload } from '../domain/QuickSessionState';
import { QuickLauncherCoordinator } from '../data/service/QuickLauncherCoordinator';
import { Breadcrumb, buildBreadcrumbs, parentPathOf } from '../domain/TreemapViewport';
import { DirectoryScopeSheet } from '../components/DirectoryScopeSheet';
import { HelpGuideSheet } from '../components/HelpGuideSheet';
import { LauncherSettingsSheet } from '../components/LauncherSettingsSheet';
import { IndexStatusPill } from '../components/IndexStatusPill';
import { PreviewPane } from '../components/PreviewPane';
import { ResultList } from '../components/ResultList';
import { SearchFilterBar } from '../components/SearchFilterBar';
import { SearchSidebar } from '../components/SearchSidebar';
import { TreemapCanvas } from '../components/TreemapCanvas';
import { TreemapInspector } from '../components/TreemapInspector';
import { ResultItem } from '../data/model/ResultItem';
import { SearchRepository } from '../data/repository/SearchRepository';
import { CopyFileTarget, FileActionService } from '../data/service/FileActionService';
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
  @Local showSettingsSheet: boolean = false;
  @Local activeHotkeyLabel: string = '';
  @Local scopeInitialSetup: boolean = false;
  @Local scopeCloseToken: number = 0;
  private listScroller: Scroller = new Scroller();
  private searchController: TextInputController = new TextInputController();
  private userToggledPanes: boolean = false;
  @Local searchInputFocused: boolean = false;
  @Local showRecentSearches: boolean = false;
  private recentBlurTimer: number = -1;
  @Local showTokenOverflowPopup: boolean = false;
  @Local searchBarWidth: number = 460;
  @Local showQuickActions: boolean = false;
  @Local quickActionIndex: number = 0;
  private deleteDialogOpen: boolean = false;
  private deleteDialogId: number = -1;
  private pendingDeleteTargets: ResultItem[] = [];
  private deletingPaths: Set<string> = new Set<string>();
  private searchCursorStart: number = 0;
  private searchCursorEnd: number = 0;
  private customExtFocused: boolean = false;
  private disposed: boolean = false;
  private authorizing: boolean = false;
  private openingDirectory: boolean = false;
  private onboardingGuideTimer: number = -1;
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
    this.activeHotkeyLabel = QuickLauncherCoordinator.getActiveHotkeyLabel();
    QuickLauncherCoordinator.setMainCallbacks(
      (payload: HandoffPayload) => {
        // 移交回主窗时自动收起所有抽屉与弹层，确保用户第一时间看到搜索结果
        this.showScopeSheet = false;
        this.showHelpSheet = false;
        this.showSettingsSheet = false;
        this.showQuickActions = false;
        this.closeDeleteDialog();
        this.viewMode = 0;
        this.vm.applyHandoff(payload);
        setTimeout(() => {
          try {
            this.getUIContext().getFocusController().requestFocus(MAIN_SEARCH_ID);
          } catch (_err) {
            // ignore
          }
        }, 40);
      },
      () => {
        this.vm.rescan();
      },
      () => {
        this.activeHotkeyLabel = QuickLauncherCoordinator.getActiveHotkeyLabel();
      }
    );
    this.initApp();
  }

  onPageShow(): void {
    this.vm.refreshWatchedRoots();
  }

  @Monitor('vm.onboardingGuideTrigger')
  onOnboardingGuideTrigger(): void {
    if (this.vm.onboardingGuideTrigger <= 0 || this.disposed) {
      return;
    }
    if (this.onboardingGuideTimer >= 0) {
      clearTimeout(this.onboardingGuideTimer);
    }
    // 稍作缓冲让首屏扫描结果先呈现，再平滑滑出使用指南；若用户正打开其它弹层则不打断。
    this.onboardingGuideTimer = setTimeout(() => {
      this.onboardingGuideTimer = -1;
      if (this.disposed || this.showHelpSheet || this.showScopeSheet || this.showSettingsSheet ||
        this.showQuickActions || this.deleteDialogOpen) {
        return;
      }
      this.openHelpSheet();
    }, 350) as number;
  }

  aboutToDisappear(): void {
    this.disposed = true;
    if (this.onboardingGuideTimer >= 0) {
      clearTimeout(this.onboardingGuideTimer);
      this.onboardingGuideTimer = -1;
    }
    if (this.recentBlurTimer >= 0) {
      clearTimeout(this.recentBlurTimer);
      this.recentBlurTimer = -1;
    }
    QuickLauncherCoordinator.setMainCallbacks(null, null, null);
    this.closeDeleteDialog();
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
    this.showRecentSearches = false;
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
   * 顶栏左区宽度：与常驻侧边栏 sidebarWidth() 保持等宽对齐，
   * 使右侧搜索框左边缘与下方结果列纵轴对齐，同时保证模式切换胶囊不被遮挡。
   */
  private topbarLeftWidth(): number {
    const pillWidth: number = this.windowWidth >= BP_WIDE ? 132 : 88;
    const unauthExtra: number = (this.vm.initialized && !this.vm.authorized) ? 74 : 0;
    const minNeeded: number = 28 + unauthExtra + pillWidth;
    return Math.max(this.sidebarWidth(), minNeeded);
  }

  private isDetailPaneVisible(): boolean {
    return this.viewMode === 1 ? this.treemapVm.inspectorVisible : this.vm.showPreview;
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
    if (event.type !== KeyType.Down || this.showScopeSheet || this.showHelpSheet || this.showSettingsSheet || this.showQuickActions || this.deleteDialogOpen) {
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

    // 系统模态删除弹窗打开时，按键全部交由系统弹窗自身处理。
    if (this.deleteDialogOpen) {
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

    // 右侧偏好设置抽屉打开时，仅无修饰键 Esc 关闭。
    if (this.showSettingsSheet) {
      if (noModifier && event.keyCode === KeyCode.KEYCODE_ESCAPE) {
        this.closeSettingsSheet();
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
      const selected: ResultItem[] = this.vm.selectedItems;
      if (selected.length > 1) {
        const joined: string = selected.map((it: ResultItem): string => it.path).join('\n');
        FileActionService.copyPath(joined).then((ok: boolean) => {
          if (!this.disposed) {
            this.showToast(ok ? `已复制 ${selected.length} 条路径` : '复制路径失败');
          }
        });
        event.stopPropagation();
      } else if (selected.length === 1) {
        this.copySelectedPathByKey(selected[0]);
        event.stopPropagation();
      }
      return;
    }

    if (ctrlPressed && !shiftPressed && event.keyCode === KeyCode.KEYCODE_C
      && !this.searchInputFocused && !this.customExtFocused && this.viewMode === 0) {
      const selected: ResultItem[] = this.vm.getSelectedItems();
      if (selected.length > 1) {
        this.batchCopyItems(selected);
        event.stopPropagation();
      } else if (selected.length === 1) {
        this.copySelectedFileByKey(selected[0]);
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
      if (this.vm.selectedPaths.length > 1) {
        this.vm.clearMultiSelect();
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
      const selected: ResultItem[] = this.vm.getSelectedItems();
      if (selected.length > 1) {
        this.requestBatchDeleteItems(selected);
        event.stopPropagation();
      } else if (selected.length === 1) {
        this.requestDeleteItem(selected[0]);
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

  private async batchCopyItems(items: ResultItem[]): Promise<void> {
    const targets: CopyFileTarget[] = items.map((it: ResultItem): CopyFileTarget => ({
      path: it.path,
      isFolder: it.isFolder,
      failed: it.failed,
    }));
    const msg: string = await FileActionService.copyFilesWithMessage(targets);
    if (!this.disposed) {
      this.showToast(msg);
    }
  }

  private deleteDialogContent(): string {
    if (this.pendingDeleteTargets.length > 1) {
      return `确定将所选的 ${this.pendingDeleteTargets.length} 个项目移至回收站吗？`;
    }
    const name: string = this.pendingDeleteTargets.length === 1 ? this.pendingDeleteTargets[0].hit.name : '';
    return `确定将「${name}」移至回收站吗？`;
  }

  @Builder
  private buildDeleteDialog(): void {
    AlertDialogV2({
      primaryTitle: '移至回收站',
      content: this.deleteDialogContent(),
      primaryButton: new AdvancedDialogV2Button({
        content: '取消',
        action: () => {
          this.closeDeleteDialog();
        },
      }),
      secondaryButton: new AdvancedDialogV2Button({
        content: '确认',
        role: ButtonRole.ERROR,
        action: () => {
          const targets: ResultItem[] = this.pendingDeleteTargets.slice();
          this.closeDeleteDialog();
          if (!this.disposed && targets.length > 0) {
            if (targets.length === 1) {
              this.executeDeleteToTrash(targets[0]);
            } else {
              this.executeBatchDeleteToTrash(targets);
            }
          }
        },
      }),
    })
  }

  private closeDeleteDialog(): void {
    this.deleteDialogOpen = false;
    this.pendingDeleteTargets = [];
    const dialogId: number = this.deleteDialogId;
    this.deleteDialogId = -1;
    if (dialogId >= 0) {
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(dialogId);
      } catch (_err) {
        // ignore if already closed
      }
    }
  }

  private requestDeleteItem(item: ResultItem): void {
    this.requestBatchDeleteItems([item]);
  }

  private requestBatchDeleteItems(items: ResultItem[]): void {
    const filtered: ResultItem[] = items.filter((it: ResultItem): boolean => !this.deletingPaths.has(it.path));
    if (this.deleteDialogOpen || filtered.length === 0) {
      return;
    }
    this.showQuickActions = false;
    this.focusWorkspace();
    this.deleteDialogOpen = true;
    this.pendingDeleteTargets = filtered;
    this.getUIContext().getPromptAction().openCustomDialog({
      builder: () => {
        this.buildDeleteDialog();
      },
      isModal: true,
      autoCancel: true,
      backgroundBlurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
      onDidDisappear: () => {
        this.deleteDialogOpen = false;
        this.pendingDeleteTargets = [];
        this.deleteDialogId = -1;
      },
    }).then((dialogId: number) => {
      if (!this.deleteDialogOpen || this.disposed) {
        try {
          this.getUIContext().getPromptAction().closeCustomDialog(dialogId);
        } catch (_err) {
          // ignore
        }
        return;
      }
      this.deleteDialogId = dialogId;
    }).catch((_err: BusinessError) => {
      this.deleteDialogOpen = false;
      this.pendingDeleteTargets = [];
      this.deleteDialogId = -1;
    });
  }

  private async executeBatchDeleteToTrash(items: ResultItem[]): Promise<void> {
    // 若同时选中了目录及其子项，按父目录前缀去重，避免重复调用回收站接口或二次扣减计数。
    const dirPrefixes: string[] = items
      .filter((it: ResultItem): boolean => it.isFolder)
      .map((it: ResultItem): string => `${it.path.replace(/\/+$/, '')}/`);
    const deduped: ResultItem[] = items.filter((it: ResultItem): boolean => {
      for (const prefix of dirPrefixes) {
        if (it.path.startsWith(prefix)) {
          return false;
        }
      }
      return true;
    });

    let okCount: number = 0;
    let needAuth: boolean = false;
    let unsupported: boolean = false;
    for (const target of deduped) {
      if (this.disposed || this.deletingPaths.has(target.path)) {
        continue;
      }
      this.deletingPaths.add(target.path);
      try {
        const res = await FileActionService.moveToTrash(target.path);
        if (this.disposed) {
          return;
        }
        if (res === 'ok' || res === 'not_found') {
          this.vm.removeDeletedItem(target.path, target.isFolder);
          okCount += 1;
        } else if (res === 'no_permission') {
          needAuth = true;
          break;
        } else if (res === 'unsupported') {
          unsupported = true;
          break;
        }
      } finally {
        this.deletingPaths.delete(target.path);
      }
    }
    if (this.disposed) {
      return;
    }
    if (okCount === deduped.length) {
      this.showToast(`已将 ${items.length} 项移入回收站`);
    } else if (unsupported) {
      this.showToast('当前设备暂不支持移入回收站');
    } else if (needAuth) {
      this.showToast(okCount > 0 ? `已移入 ${okCount} 项，其余需重新授权写入权限` : '缺少写入权限，请重新授权');
      this.reauthorizeForWrite();
    } else if (okCount > 0) {
      this.showToast(`已移入 ${okCount} 项，${deduped.length - okCount} 项失败`);
    } else {
      this.showToast('移入回收站失败');
    }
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

  private async executeDeleteToTrash(target: ResultItem): Promise<void> {
    if (this.deletingPaths.has(target.path)) {
      return;
    }
    this.deletingPaths.add(target.path);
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

  private openSettingsSheet(): void {
    this.focusWorkspace();
    this.getUIContext().animateTo({ duration: 240, curve: Curve.Friction }, () => {
      this.showHelpSheet = false;
      this.showSettingsSheet = true;
    });
  }

  private closeSettingsSheet(): void {
    this.getUIContext().animateTo({ duration: 220, curve: Curve.Friction }, () => {
      this.showSettingsSheet = false;
    });
  }

  private openHelpSheet(): void {
    this.vm.markOnboardingGuideShown();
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
    .height(44)
    .padding({ left: AppSpace.lg, right: AppSpace.lg })
  }

  /** 空间分布右侧内容区：（面包屑/Canvas）+ 可折叠详情栏（左侧栏由外层工作区跨模式常驻复用）。 */
  @Builder
  private treemapWorkspace() {
    Row() {
      Column() {
        this.treemapToolbar()
        Divider().strokeWidth(0.5).color(AppColor.divider)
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
        .padding(AppSpace.sm)
      }
      .layoutWeight(1)
      .height('100%')
      .backgroundColor(AppColor.surface)

      if (this.treemapVm.inspectorVisible) {
        Column() {
          TreemapInspector({
            vm: this.treemapVm,
            onInteract: () => {
              this.focusWorkspace();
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
    .layoutWeight(1)
    .height('100%')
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
          // 左侧：模式切换（与常驻侧边栏等宽，右边缘与结果列纵轴对齐；应用名由系统顶框承载）
          Row({ space: AppSpace.sm }) {
            this.modeSwitch()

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
                  ? '在空间分布中筛选文件…'
                  : '搜索文件名，支持拼音、分词与模糊匹配',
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
                  if (this.recentBlurTimer >= 0) {
                    clearTimeout(this.recentBlurTimer);
                    this.recentBlurTimer = -1;
                  }
                  this.searchInputFocused = true;
                  this.showRecentSearches = true;
                  this.vm.refreshWatchedRoots();
                })
                .onBlur(() => {
                  this.searchInputFocused = false;
                  this.vm.setComposingIme(false);
                  // 延迟 160ms 收起最近搜索胶囊，确保鼠标点击胶囊或删除叉号时先完成 onClick。
                  if (this.recentBlurTimer >= 0) {
                    clearTimeout(this.recentBlurTimer);
                  }
                  this.recentBlurTimer = setTimeout(() => {
                    this.recentBlurTimer = -1;
                    if (!this.searchInputFocused) {
                      this.showRecentSearches = false;
                    }
                  }, 160) as number;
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
                  this.vm.recordRecentSearch();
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

          // 右侧：一体化索引状态/重扫翻页胶囊 + 详情开关（列表与空间分布共用）+ 目录管理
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
              onDoneReveal: () => {},
            })

            // 右侧详情栏开关（列表模式控制 PreviewPane，空间分布模式控制 TreemapInspector）
            Row({ space: 5 }) {
              SymbolGlyph($r('sys.symbol.info_circle'))
                .fontSize(15)
                .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                .fontColor(['#6366F1', '#A5B4FC'])
                .symbolEffect(
                  new ScaleSymbolEffect(EffectScope.WHOLE, EffectDirection.UP),
                  this.isDetailPaneVisible()
                )
              if (this.windowWidth >= BP_COMPACT) {
                Text('详情')
                  .fontSize(AppText.caption)
                  .fontWeight(this.isDetailPaneVisible() ? FontWeight.Medium : FontWeight.Regular)
                  .fontColor(this.isDetailPaneVisible() ? AppColor.textPrimary : AppColor.textSecondary)
              }
            }
            .height(32)
            .padding({ left: 10, right: 10 })
            .borderRadius(9)
            .accessibilityText('切换详情面板')
            .backgroundColor(this.isDetailPaneVisible() ? AppColor.rowSelected : Color.Transparent)
            .hoverEffect(HoverEffect.Highlight)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
            .onClick(() => {
              if (this.viewMode === 1) {
                this.getUIContext().animateTo({ duration: 240, curve: Curve.Friction }, () => {
                  this.treemapVm.toggleInspector();
                });
              } else {
                this.userToggledPanes = true;
                this.getUIContext().animateTo({ duration: 240, curve: Curve.Friction }, () => {
                  this.vm.togglePreview();
                });
              }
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

            Stack() {
              SymbolGlyph($r('sys.symbol.gearshape'))
                .fontSize(15)
                .fontColor([this.showSettingsSheet ? AppColor.iconPrimary : AppColor.iconSecondary])
            }
            .width(32)
            .height(32)
            .borderRadius(9)
            .accessibilityText('偏好设置')
            .backgroundColor(this.showSettingsSheet ? AppColor.rowSelected : Color.Transparent)
            .hoverEffect(HoverEffect.Highlight)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
            .onClick(() => {
              if (this.showSettingsSheet) {
                this.closeSettingsSheet();
              } else {
                this.openSettingsSheet();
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

        // 主体工作区：左侧常驻侧边栏跨模式复用同一实例（切换列表/空间分布零闪烁），右侧内容区互斥切换。
        Row() {
          this.sidebarPane(this.viewMode === 1)

          if (this.viewMode === 1) {
            this.treemapWorkspace()
          } else {
            // 中间：通栏无框搜索工作区（顶部筛选条 + 0.5px 发丝线 + 纯平结果列表）
            Column() {
              if (this.showRecentSearches && this.vm.query.trim().length === 0 &&
                this.vm.queryTokens.length === 0 && this.vm.recentSearches.length > 0) {
                Row({ space: 6 }) {
                  Text('最近')
                    .fontSize(AppText.micro)
                    .fontColor(AppColor.textTertiary)
                    .flexShrink(0)

                  Scroll() {
                    Row({ space: 6 }) {
                      ForEach(this.vm.recentSearches, (term: string) => {
                        Row({ space: 4 }) {
                          Text(term)
                            .fontSize(AppText.micro)
                            .fontColor(AppColor.textPrimary)
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .constraintSize({ maxWidth: 140 })
                            .onClick(() => {
                              if (this.recentBlurTimer >= 0) {
                                clearTimeout(this.recentBlurTimer);
                                this.recentBlurTimer = -1;
                              }
                              this.showRecentSearches = false;
                              this.vm.applyRecentSearch(term);
                              this.treemapVm.onQueryChanged(term);
                              this.focusSearch();
                            })
                          Stack() {
                            SymbolGlyph($r('sys.symbol.xmark'))
                              .fontSize(9)
                              .fontColor([AppColor.textTertiary])
                          }
                          .width(16)
                          .height(16)
                          .borderRadius(8)
                          .hoverEffect(HoverEffect.Highlight)
                          .onClick(() => {
                            if (this.recentBlurTimer >= 0) {
                              clearTimeout(this.recentBlurTimer);
                              this.recentBlurTimer = -1;
                            }
                            this.vm.removeRecentSearchItem(term);
                            if (this.vm.recentSearches.length > 0) {
                              this.focusSearch();
                            }
                          })
                        }
                        .height(24)
                        .padding({ left: 9, right: 5 })
                        .borderRadius(12)
                        .backgroundColor(AppColor.subtleSurface)
                        .border({ width: 0.5, color: AppColor.cardBorder })
                        .hoverEffect(HoverEffect.Highlight)
                        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                      }, (term: string): string => term)
                    }
                  }
                  .scrollable(ScrollDirection.Horizontal)
                  .scrollBar(BarState.Off)
                  .layoutWeight(1)

                  Text('清空')
                    .fontSize(AppText.micro)
                    .fontColor(AppColor.textTertiary)
                    .padding({ left: 6, right: 6, top: 3, bottom: 3 })
                    .borderRadius(6)
                    .hoverEffect(HoverEffect.Highlight)
                    .onClick(() => {
                      if (this.recentBlurTimer >= 0) {
                        clearTimeout(this.recentBlurTimer);
                        this.recentBlurTimer = -1;
                      }
                      this.vm.clearRecentSearches();
                      this.showRecentSearches = false;
                    })
                }
                .width('100%')
                .height(34)
                .padding({ left: AppSpace.lg, right: AppSpace.lg })
                .backgroundColor(AppColor.surface)
                .border({ width: { bottom: 0.5 }, color: { bottom: AppColor.divider } })
                .onTouch((event: TouchEvent) => {
                  if (event.type === TouchType.Down && this.recentBlurTimer >= 0) {
                    clearTimeout(this.recentBlurTimer);
                    this.recentBlurTimer = -1;
                  }
                })
                .transition(
                  TransitionEffect.OPACITY
                    .animation({ duration: 150, curve: Curve.EaseOut })
                )
              }

              Row() {
                SearchFilterBar({
                  vm: this.vm,
                  onCustomFocusChange: (focused: boolean) => {
                    this.customExtFocused = focused;
                  },
                  onInteract: () => {
                    this.focusWorkspace();
                  },
                })
              }
              .width('100%')
              .padding({ left: AppSpace.lg, right: AppSpace.lg, top: AppSpace.sm, bottom: AppSpace.sm })

              Divider().strokeWidth(0.5).color(AppColor.divider)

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
            .backgroundColor(AppColor.surface)

            // 右侧：通顶通底无圆角详情栏（与空间分布详情栏视觉完全统一）
            if (this.vm.showPreview) {
              Column() {
                PreviewPane({
                  item: this.vm.selectedItem,
                  selectedPath: this.vm.selectedPath,
                  selectedItems: this.vm.selectedItems,
                  paneWidth: this.previewWidth(),
                  onInteract: () => {
                    this.focusWorkspace();
                  },
                  onRequestDelete: (target: ResultItem) => {
                    this.requestDeleteItem(target);
                  },
                  onBatchCopy: (items: ResultItem[]) => {
                    this.batchCopyItems(items);
                  },
                  onBatchDelete: (items: ResultItem[]) => {
                    this.requestBatchDeleteItems(items);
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
        }
        .width('100%')
        .layoutWeight(1)
        .backgroundColor(AppColor.surface)
        .clip(true)
      }
        .width('100%')
        .height('100%')
        .backgroundColor(AppColor.surface)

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

        // 右侧滑出式「偏好设置」抽屉
        if (this.showSettingsSheet) {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor(AppColor.scrim)
            .transition(
              TransitionEffect.OPACITY
                .animation({ duration: 200, curve: Curve.EaseOut })
            )
            .onClick(() => {
              this.closeSettingsSheet();
            })

          Column() {
            LauncherSettingsSheet({
              sheetWidth: Math.min(420, Math.max(350, Math.round(this.windowWidth * 0.36))),
              onClose: () => {
                this.closeSettingsSheet();
              }
            })
          }
          .height('100%')
          .alignSelf(ItemAlign.End)
          .position({ right: 0, top: 0 })
          .transition(
            TransitionEffect.translate({ x: 420 })
              .combine(TransitionEffect.OPACITY)
              .animation({ duration: 240, curve: Curve.Friction })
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
              activeHotkeyLabel: this.activeHotkeyLabel,
              onClose: () => {
                this.closeHelpSheet();
              },
              onTrySyntax: (sample: string) => {
                this.trySyntaxFromGuide(sample);
              },
              onOpenSettings: () => {
                this.openSettingsSheet();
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
