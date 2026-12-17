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
import { SimilarListModel, SimilarMappingInput, SimilarRowRef } from '../domain/SimilarListModel';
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
const SCOPE_SHEET_FOCUS_ID: string = 'scope_sheet_focus_anchor';
const SETTINGS_SHEET_FOCUS_ID: string = 'settings_sheet_focus_anchor';
const HELP_SHEET_FOCUS_ID: string = 'help_sheet_focus_anchor';
const QUICK_ACTIONS_FOCUS_ID: string = 'quick_actions_focus_anchor';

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
/** 更窄断点：顶栏状态胶囊收起计数文字，仅保留刷新图标与无障碍状态，进一步把宽度让给搜索框。 */
const BP_NARROW: number = 640;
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
  /** 相似结果独立 List 的 Scroller（P2-19：键盘选中相似项时滚动它而不是主列表）。 */
  private similarScroller: Scroller = new Scroller();
  private searchController: TextInputController = new TextInputController();
  @Local searchInputFocused: boolean = false;
  /**
   * 工作台焦点所有权（P1-10）：
   * 仅当 `workspace_focus_anchor` 真正持有系统焦点时为 true，由锚点 `.onFocus/.onBlur` 维护。
   * 根级 `onKeyEvent` 只在此状态下接管 Enter/Space/↑↓/Delete/数字键等单键快捷键；
   * Tab 到侧栏、顶栏或结果行内按钮后，Enter/Space 交由控件自身处理，不会误开搜索结果。
   * 注意：精确的 Tab 顺序与隐式可聚焦容器行为仍需在 2in1 真机/模拟器逐项验证。
   */
  @Local workspaceFocused: boolean = false;
  @Local showRecentSearches: boolean = false;
  private recentBlurTimer: number = -1;
  @Local showTokenOverflowPopup: boolean = false;
  @Local searchBarWidth: number = 460;
  @Local showQuickActions: boolean = false;
  @Local quickActionIndex: number = 0;
  @Local deleteDialogOpen: boolean = false;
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
  /** 上次已提示的授权激活异常文案（去重），空串表示当前无待提示通知。 */
  private lastActivationNotice: string = '';
  /** 同一份引擎状态既喂列表也喂空间视图；保存引用以便销毁时精确反注册。 */
  private statusListener: (status: EngineStatus) => void = (status: EngineStatus): void => {
    this.treemapVm.onEngineStatus(status);
  };

  private async handleDirectorySaved(): Promise<void> {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'handleDirectorySaved callback triggered');
    // 先等新范围/排除规则真正重载并提交给引擎，再让空间分布按新配置重算；
    // 否则 refreshNow() 可能仍读到旧 activeRoot/旧扫描参数，只能等下一次轮询纠正。
    await this.vm.refreshSelection();
    if (this.disposed) {
      return;
    }
    // 范围变化后立即让空间分布按最新索引重算（当前根失效时由 TreemapViewModel 自行回退）。
    this.refreshTreemapAfterMutation();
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
        this.closeDeleteDialog(false);
        this.viewMode = 0;
        this.vm.applyHandoff(payload);
        setTimeout(() => {
          try {
            this.getUIContext().getFocusController().requestFocus(MAIN_SEARCH_ID);
          } catch (_err) {
            // ignore
          }
        }, 120);
      },
      () => {
        this.vm.rescan();
      },
      () => {
        this.activeHotkeyLabel = QuickLauncherCoordinator.getActiveHotkeyLabel();
      },
      // 快搜窗口成功删除后同步主窗列表与空间分布；第四参由 QuickLauncherCoordinator 提供（可空）。
      (path: string, isDir: boolean) => {
        this.vm.removeDeletedItem(path, isDir);
        this.refreshTreemapAfterMutation();
      }
    );
    this.initApp();
  }

  /**
   * 页面可见性（P3-06）：Index 是 @Entry 页面，由系统生命周期驱动。
   * onPageShow/onPageHide 仅对应页面级前后台切换；本文件的抽屉/快捷动作层都是页内浮层，
   * 不会触发 onPageHide（真机上若 ArkUI 语义有差异需复核：浮层打开不应暂停轮询/watcher）。
   */
  onPageShow(): void {
    this.vm.onPageShow();
  }

  onPageHide(): void {
    this.vm.onPageHide();
  }

  /** 搜索失败（核心层保留旧结果并写入 searchError）：轻提示一次，空态由 ResultList 展示错误文案。 */
  @Monitor('vm.searchErrorAt')
  onSearchErrorChanged(): void {
    if (this.disposed || this.vm.searchError.length === 0) {
      return;
    }
    const raw: string = this.vm.searchError;
    const detail: string = raw.length > 36 ? `${raw.slice(0, 36)}…` : raw;
    // 核心层文案本身已是「搜索失败，请稍后重试」，避免再拼成「搜索失败：搜索失败…」。
    this.showToast(raw.startsWith('搜索失败') ? detail : `搜索失败：${detail}`);
  }

  /** 快捷动作层依附于当前选中项：选中项被清空（新查询/删除/列表刷新）时自动收起并归还焦点，避免键位被空层吞掉。 */
  @Monitor('vm.selectedItem')
  onSelectedItemChanged(): void {
    if (this.showQuickActions && this.vm.selectedItem === null) {
      this.showQuickActions = false;
      this.restoreWorkspaceFocus();
    }
  }

  /**
   * 授权激活瞬时异常（如冷启动 IPC 失败但本地授权仍保留）不能静默：
   * 把核心层 `activationNotice` 作为轻提示呈现；同一文案只提示一次，清空后允许再次提示。
   */
  @Monitor('vm.activationNotice')
  onActivationNoticeChanged(): void {
    const notice: string = this.vm.activationNotice.trim();
    if (notice.length === 0) {
      this.lastActivationNotice = '';
      return;
    }
    if (this.disposed || notice === this.lastActivationNotice) {
      return;
    }
    this.lastActivationNotice = notice;
    // 稍作延迟，避开 initApp 初始化瞬间，待首帧稳定后再提示。
    setTimeout((): void => {
      if (!this.disposed) {
        this.showToast(notice);
      }
    }, 400) as number;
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
    QuickLauncherCoordinator.setMainCallbacks(null, null, null, null);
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
    this.focusNodeLater(SCOPE_SHEET_FOCUS_ID);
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

  /** 等模态层状态落地（背景重新启用）后再聚焦搜索框，避免对仍处于 disabled 的输入框 requestFocus。 */
  private focusSearchLater(): void {
    setTimeout((): void => {
      if (this.disposed || this.isModalOpen()) {
        return;
      }
      this.focusSearch();
    }, 80) as number;
  }

  /** 任一页内模态层（抽屉 / 快捷动作 / 删除确认）打开时，背景主界面必须不可交互且不可获焦。 */
  private isModalOpen(): boolean {
    return this.showScopeSheet || this.showHelpSheet || this.showSettingsSheet
      || this.showQuickActions || this.deleteDialogOpen;
  }

  /** 延迟把焦点送进刚挂载的模态面板（等过渡首帧与背景禁用态生效）。 */
  private focusNodeLater(id: string): void {
    setTimeout((): void => {
      if (this.disposed || !this.isModalOpen()) {
        return;
      }
      try {
        this.getUIContext().getFocusController().requestFocus(id);
      } catch (err) {
        const e = err as BusinessError;
        hilog.warn(LOG_DOMAIN, LOG_TAG, `focusNodeLater(${id}) failed: ${e.code} ${e.message}`);
      }
    }, 80) as number;
  }

  /** 关闭模态层后把焦点还给工作台锚点（仅在没有其它模态层打开、且未销毁时）。 */
  private restoreWorkspaceFocus(): void {
    setTimeout((): void => {
      if (this.disposed || this.isModalOpen()) {
        return;
      }
      this.focusWorkspace();
    }, 60) as number;
  }

  /** 目录范围保存 / 删除等作用域变化后，通知空间分布立即按最新索引重算（不切换视图）。 */
  private refreshTreemapAfterMutation(): void {
    this.treemapVm.refreshNow();
  }

  private closeScopeSheet(): void {
    this.getUIContext().animateTo({ duration: 220, curve: Curve.Friction }, () => {
      this.showScopeSheet = false;
      this.scopeInitialSetup = false;
    });
    this.restoreWorkspaceFocus();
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
    // 窄窗也不得溢出：按窗口宽度收窄（组件内部再做一次自钳制）。
    return Math.min(Math.max(this.windowWidth - 24, 360), 740);
  }

  private settingsSheetWidth(): number {
    const desired: number = Math.min(420, Math.max(340, Math.round(this.windowWidth * 0.36)));
    return Math.min(desired, Math.max(280, this.windowWidth - 24));
  }

  private helpSheetWidth(): number {
    const desired: number = Math.min(480, Math.max(360, Math.round(this.windowWidth * 0.42)));
    return Math.min(desired, Math.max(280, this.windowWidth - 24));
  }

  private quickActionsWidth(): number {
    return Math.min(320, Math.max(240, this.windowWidth - 32));
  }

  /** 条件胶囊溢出弹层文案：过长条件截断展示，完整条件仍可逐个点胶囊删除。 */
  private tokenOverflowMessage(): string {
    const joined: string = this.vm.queryTokens.map((t: QueryToken): string => t.label).join(' · ');
    return joined.length > 240 ? `${joined.slice(0, 240)}…` : joined;
  }

  /**
   * P2-20：低于 820vp 收起侧边栏，把横向空间让给搜索框与结果列表。
   * 例外：存在非「全部」分类筛选时必须保留侧栏，否则该筛选在窄窗下既不可见也无法清除
   * （目录筛选在搜索栏有独立胶囊，分类筛选只在侧栏有入口）。清除分类后侧栏自动收起。
   */
  private showSidebar(): boolean {
    return this.windowWidth >= BP_COMPACT || this.vm.activeMask !== KIND_ALL;
  }

  /** P2-20：低于 820vp 预览/空间详情自动隐藏，不受用户此前手动开关影响；详情开关按钮同时隐藏。 */
  private canShowDetailPane(): boolean {
    return this.windowWidth >= BP_COMPACT;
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
      // 侧栏隐藏后可用宽度更大，不再沿用旧的 340 上限；上限本身不阻止窄于上限时继续收缩。
      return 520;
    }
    return 480;
  }

  /**
   * 顶栏左区宽度：与常驻侧边栏 sidebarWidth() 保持等宽对齐，
   * 使右侧搜索框左边缘与下方结果列纵轴对齐，同时保证模式切换胶囊不被遮挡。
   */
  private topbarLeftWidth(): number {
    const segBlock: number = this.modeSegWidth() * 2 + 4 + AppSpace.md + AppSpace.sm;
    const unauthExtra: number = (this.vm.initialized && !this.vm.authorized) ? 70 : 0;
    if (!this.showSidebar()) {
      // 侧栏隐藏时左区只保留模式切换（+ 未授权胶囊），不再为对齐侧栏固定占 210vp。
      return segBlock + unauthExtra;
    }
    const pillWidth: number = this.windowWidth >= BP_WIDE ? 132 : 88;
    const minNeeded: number = 28 + unauthExtra + pillWidth;
    return Math.max(this.sidebarWidth(), minNeeded);
  }

  private isDetailPaneVisible(): boolean {
    if (!this.canShowDetailPane()) {
      return false;
    }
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
    this.windowWidth = width;
    // 断点行为完全由 windowWidth 派生（侧栏/预览/详情开关按条件渲染），不再依赖 userToggledPanes：
    // 窄窗此前手动开/关过预览都不会让 272vp 预览重新挤进 820vp 以下窗口；拉宽后恢复用户原偏好。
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
        this.restoreWorkspaceFocus();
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
      if (this.vm.selectedItem !== null && !this.vm.searchPending) {
        this.quickActionIndex = 0;
        this.showQuickActions = true;
        this.focusWorkspace();
        this.focusNodeLater(QUICK_ACTIONS_FOCUS_ID);
        event.stopPropagation();
      }
      return;
    }

    if (ctrlPressed && shiftPressed && event.keyCode === KeyCode.KEYCODE_C
      && !this.vm.searchPending && !this.searchInputFocused && !this.customExtFocused) {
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
      && this.workspaceFocused && !this.vm.searchPending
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

    // 空间模式下 Esc 应优先作用于空间视图（复位缩放/清分类），
    // 即使用户此刻用 Tab 把焦点停在顶栏或侧栏控件上，也不应落到列表的“清关键词”语义。
    // 输入框聚焦时例外：保留 Esc 清空搜索词/失焦的文本编辑习惯。
    if (this.viewMode === 1 && event.keyCode === KeyCode.KEYCODE_ESCAPE
      && !this.searchInputFocused && !this.customExtFocused) {
      if (this.handleTreemapKey(event)) {
        event.stopPropagation();
        return;
      }
    }

    // P1-10：仅工作台锚点真正持有焦点时，空间模式才接管单键；焦点在顶栏/侧栏/按钮时交给控件自身。
    // 输入框聚焦时不抢，Esc 仍走下面的「清空搜索词」分支。
    if (this.viewMode === 1 && this.workspaceFocused && !this.searchInputFocused && !this.customExtFocused) {
      if (this.handleTreemapKey(event)) {
        event.stopPropagation();
      }
      return;
    }

    // P3-09：工作台 Esc 与输入框 Esc 保持同一逐级清空顺序：
    // 多选 → 关键词 → 条件胶囊 → 目录范围胶囊 → 交还工作台/控件。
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
      if (this.vm.activeRootPath.length > 0) {
        this.vm.clearRootFilter();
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
      // 箭头：仅「工作台获焦」或「搜索框内按 ↓」（保留从搜索框直接下移选中的既有行为）生效；
      // 焦点在侧栏/顶栏控件上时交给控件自身做方向键导航。
      if (this.customExtFocused || (!this.workspaceFocused && !this.searchInputFocused)) {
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
      if (this.customExtFocused || (!this.workspaceFocused && !this.searchInputFocused)) {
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

    // 仅工作台锚点获焦时，承接无修饰键 Enter 打开、Space 快速预览与 Delete 删除；
    // Tab 到侧栏/顶栏按钮后这些键必须只触发控件自身，不得打开结果。
    if ((event.keyCode === KeyCode.KEYCODE_ENTER || event.keyCode === KeyCode.KEYCODE_NUMPAD_ENTER)
      && this.workspaceFocused && !this.searchInputFocused && !this.customExtFocused) {
      if (this.vm.similarFocused && SimilarListModel.isHeaderInteractive(this.vm.similarState)) {
        this.vm.toggleSimilarSection();
        this.scrollSelectionIntoView(this.vm.hits.length);
        event.stopPropagation();
        return;
      }
      if (this.openCurrentSelection()) {
        event.stopPropagation();
      }
      return;
    }

    if (event.keyCode === KeyCode.KEYCODE_SPACE
      && this.workspaceFocused && !this.vm.searchPending && !this.searchInputFocused && !this.customExtFocused) {
      if (this.vm.similarFocused && SimilarListModel.isHeaderInteractive(this.vm.similarState)) {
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
      && this.workspaceFocused && !this.vm.searchPending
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

  /**
   * 打开当前选中项（P1-09）：只认 VM 的 `selectedItem`，不再在为空时自动选首条。
   * 用户一改查询/筛选，核心层会立即清空 selectedItem 并置 searchPending；此时 Enter 必须无操作，
   * 否则会重新打开旧列表的首条文件。
   */
  private openCurrentSelection(): boolean {
    // 防抖计时器或主查询在途期间不复用旧列表的选中项；核心层同时已清空 selectedItem，双重保险。
    if (this.vm.searchPending) {
      return false;
    }
    const target: ResultItem | null = this.vm.selectedItem;
    if (target === null) {
      return false;
    }
    this.openSelectedByKey(target);
    return true;
  }

  /**
   * P2-19：`moveSelection` 返回的是「主结果 + 折叠头 + 相似结果」的混合虚拟行下标。
   * 用 SimilarListModel.resolveRow 换算成所属列表与本地行下标，分别滚动主列表或相似列表的独立 Scroller，
   * 避免选中屏外相似项时误滚主列表。
   */
  private scrollSelectionIntoView(rowIndex: number): void {
    const mapping: SimilarMappingInput = {
      primaryCount: this.vm.hits.length,
      similarCount: this.vm.similarHits.length,
      state: this.vm.similarState,
    };
    const ref: SimilarRowRef | null = SimilarListModel.resolveRow(rowIndex, mapping);
    if (ref === null) {
      return;
    }
    try {
      if (ref.kind === 'primary') {
        this.listScroller.scrollToIndex(ref.index, true, ScrollAlign.AUTO);
      } else if (ref.kind === 'similar') {
        this.similarScroller.scrollToIndex(ref.index, true, ScrollAlign.AUTO);
      } else {
        // 折叠头是主列表与相似列表之间的独立行，无法直接 scrollToIndex：
        // 把主列表末尾滚到视口底部，并让相似列表回顶，保证头部紧随其后可见。
        if (this.vm.hits.length > 0) {
          this.listScroller.scrollToIndex(this.vm.hits.length - 1, true, ScrollAlign.END);
        }
        this.similarScroller.scrollToIndex(0);
      }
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

  private closeDeleteDialog(restoreFocus: boolean = true): void {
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
    // 系统模态确认框关闭后把焦点交还工作台，避免背景重新启用后没有焦点承接。
    // 快搜移交路径会自行把焦点送入搜索框，因此传 false 避免两处 requestFocus 竞态。
    if (restoreFocus) {
      this.restoreWorkspaceFocus();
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
      // 只有实际拿到读写模式才能宣称成功；仍为只读时明确告知原因，不误导用户反复点删除。
      const mode: string = await this.vm.reauthorizeForWrite();
      if (this.disposed) {
        return;
      }
      if (mode === 'rw') {
        this.showToast('写入权限已更新，请重新删除');
      } else if (mode === 'ro') {
        this.showToast('仍为只读授权，无法移入回收站；请在系统设置中开启文件管理写入权限后重试');
      }
    } catch (_err) {
      if (!this.disposed) {
        this.showToast('重新授权失败，请稍后重试');
      }
    } finally {
      this.authorizing = false;
    }
  }

  /**
   * 目录范围抽屉内确认「撤销目录授权」后的收尾（P2-33）：
   * 核心层完成撤销并清空范围后（true = 已清除），立即让空间分布按最新索引重算；
   * 未清除/异常时给出失败提示。抽屉确认 UI 负责随后调用 onClose 关闭。
   */
  private async revokeAuthorizationFromSheet(): Promise<void> {
    try {
      const cleared: boolean = await this.vm.revokeAuthorization();
      if (this.disposed) {
        return;
      }
      this.refreshTreemapAfterMutation();
      if (!cleared) {
        this.showToast('撤销目录授权失败，请稍后重试');
      }
    } catch (_err) {
      if (!this.disposed) {
        this.showToast('撤销目录授权失败，请稍后重试');
      }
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
    // 快捷动作层关闭后先把焦点交还工作台；若动作随后打开删除确认框，restore 会因 isModalOpen() 自动跳过。
    this.restoreWorkspaceFocus();
    if (target === null || actions.length === 0) {
      return;
    }
    if (this.vm.searchPending) {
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
    // 快捷动作层由面板容器统一持焦、根级键盘处理器驱动高亮与执行：
    // 行内不再单独获焦，避免 Tab 停到某一行后 Enter 同时触发控件 onClick 与根级 runQuickAction 造成双执行。
    .focusable(false)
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
          .focusable(false)
          .onClick(() => {
            this.showQuickActions = false;
            this.restoreWorkspaceFocus();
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
        .id(QUICK_ACTIONS_FOCUS_ID)
        .focusable(true)
        .focusOnTouch(true)
        .width(this.quickActionsWidth())
        .padding({ left: 8, right: 8, top: 8, bottom: 8 })
        .borderRadius(14)
        .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK, {
          policy: BlurStyleActivePolicy.ALWAYS_ACTIVE,
        })
        .border({ width: 0.6, color: AppColor.glassBorder })
        .shadow({ radius: 28, color: AppColor.sheetShadow, offsetX: 0, offsetY: 10 })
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
    this.focusNodeLater(SETTINGS_SHEET_FOCUS_ID);
  }

  private closeSettingsSheet(): void {
    this.getUIContext().animateTo({ duration: 220, curve: Curve.Friction }, () => {
      this.showSettingsSheet = false;
    });
    this.restoreWorkspaceFocus();
  }

  private openHelpSheet(): void {
    this.vm.markOnboardingGuideShown();
    this.focusWorkspace();
    this.getUIContext().animateTo({ duration: 240, curve: Curve.Friction }, () => {
      this.showHelpSheet = true;
    });
    this.focusNodeLater(HELP_SHEET_FOCUS_ID);
  }

  /** `restoreFocus=false` 用于「点击语法示例」：关闭后焦点应直接进入搜索框，不能被工作台抢占。 */
  private closeHelpSheet(restoreFocus: boolean = true): void {
    this.getUIContext().animateTo({ duration: 220, curve: Curve.Friction }, () => {
      this.showHelpSheet = false;
    });
    if (restoreFocus) {
      this.restoreWorkspaceFocus();
    }
  }

  private trySyntaxFromGuide(sample: string): void {
    this.closeHelpSheet(false);
    if (this.viewMode !== 0) {
      this.switchViewMode(0);
    }
    this.vm.onQueryChanged(sample);
    this.focusSearchLater();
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
        .shadow({ radius: 6, color: AppColor.cardShadow, offsetX: 0, offsetY: 1 })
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

      if (this.treemapVm.inspectorVisible && this.canShowDetailPane()) {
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
        // 仅允许程序化 requestFocus，不成为 Tab 顺序里的隐形停靠点（-1 = 可获焦但 Tab 不可达）。
        .tabIndex(-1)
        // P1-10：工作台焦点所有权唯一来源。只有锚点真正获焦时根级单键快捷键才生效。
        .onFocus(() => {
          this.workspaceFocused = true;
        })
        .onBlur(() => {
          this.workspaceFocused = false;
        })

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
                    .constraintSize({ maxWidth: this.windowWidth >= BP_COMPACT ? 112 : 84 })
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
                        message: this.tokenOverflowMessage(),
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
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .constraintSize({ maxWidth: this.windowWidth >= BP_COMPACT ? 164 : 100 })
                        SymbolGlyph($r('sys.symbol.xmark'))
                          .fontSize(10)
                          .fontColor([AppColor.iconSecondary])
                      }
                      .height(24)
                      .padding({ left: 8, right: 6 })
                      .constraintSize({ maxWidth: this.windowWidth >= BP_COMPACT ? 204 : 134 })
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
          .padding({
            left: this.showSidebar() ? AppSpace.md : AppSpace.sm,
            right: this.showSidebar() ? AppSpace.md : AppSpace.sm,
          })
          .justifyContent(FlexAlign.Start)
          .alignItems(VerticalAlign.Center)

          // 右侧：一体化索引状态/重扫翻页胶囊 + 详情开关（列表与空间分布共用）+ 目录管理
          Row({ space: this.windowWidth >= BP_NARROW ? AppSpace.sm : 4 }) {
            IndexStatusPill({
              authorized: this.vm.authorized,
              selectedCount: this.vm.selectedCount,
              scanning: this.vm.scanning,
              calibrating: this.vm.calibrating,
              indexedCount: this.vm.indexedCount,
              scanError: this.vm.scanError,
              failedCount: this.vm.failedCount,
              lastScanSucceeded: this.vm.lastScanSucceeded,
              rescanCooldownActive: this.vm.rescanCooldownActive,
              compact: this.windowWidth < BP_NARROW,
              onRescan: (): boolean => {
                const ok: boolean = this.vm.rescan();
                if (!ok) {
                  // 仅真实失败给失败提示；节流给中性提示；扫描中/未授权/空范围不打扰。
                  const reason: string = this.vm.rescanBlockedReason;
                  if (reason === 'failed') {
                    this.showToast('刷新触发失败，请稍后重试');
                  } else if (reason === 'throttled') {
                    this.showToast('刷新太频繁，请稍后再试');
                  }
                }
                return ok;
              },
            })

            // 右侧详情栏开关（列表模式控制 PreviewPane，空间分布模式控制 TreemapInspector）。
            // 窄窗下详情栏强制自动收起，开关一并隐藏，避免点了也无法显示。
            if (this.canShowDetailPane()) {
              Row({ space: 5 }) {
                SymbolGlyph($r('sys.symbol.info_circle'))
                  .fontSize(15)
                  .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                  .fontColor(['#6366F1', '#A5B4FC'])
                  .symbolEffect(
                    new ScaleSymbolEffect(EffectScope.WHOLE, EffectDirection.UP),
                    this.isDetailPaneVisible()
                  )
                Text('详情')
                  .fontSize(AppText.caption)
                  .fontWeight(this.isDetailPaneVisible() ? FontWeight.Medium : FontWeight.Regular)
                  .fontColor(this.isDetailPaneVisible() ? AppColor.textPrimary : AppColor.textSecondary)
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
                  this.getUIContext().animateTo({ duration: 240, curve: Curve.Friction }, () => {
                    this.vm.togglePreview();
                  });
                }
              })
            }

            // 索引范围半模态入口
            Row({ space: 5 }) {
              SymbolGlyph($r('sys.symbol.folder'))
                .fontSize(15)
                .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                .fontColor(['#D97706', '#F59E0B'])
              if (this.windowWidth >= BP_COMPACT) {
                Text('范围')
                  .fontSize(AppText.caption)
                  .fontWeight(this.showScopeSheet ? FontWeight.Medium : FontWeight.Regular)
                  .fontColor(this.showScopeSheet ? AppColor.textPrimary : AppColor.textSecondary)
              }
            }
            .height(32)
            .padding({ left: this.windowWidth >= BP_COMPACT ? 10 : 8, right: this.windowWidth >= BP_COMPACT ? 10 : 8 })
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
        .padding({ right: this.windowWidth >= BP_COMPACT ? AppSpace.lg : AppSpace.sm })
        .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
          policy: BlurStyleActivePolicy.ALWAYS_ACTIVE,
        })
        .border({ width: { bottom: 0.5 }, color: { bottom: AppColor.cardBorder } })

        // 主体工作区：左侧常驻侧边栏跨模式复用同一实例（切换列表/空间分布零闪烁），右侧内容区互斥切换。
        Row() {
          // P2-20：窄窗（< 820vp）收起侧边栏，把宽度让给搜索框与结果；拉宽后恢复。
          if (this.showSidebar()) {
            this.sidebarPane(this.viewMode === 1)
          }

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
                similarScroller: this.similarScroller,
                scrollResetToken: this.vm.scrollResetToken,
                onRequestAuth: () => {
                  this.requestAuthorize();
                },
                onRowInteract: () => {
                  // 菜单关闭回调可能晚于删除确认框打开：模态期间绝不把焦点从系统弹窗抢回锚点。
                  if (!this.isModalOpen()) {
                    this.focusWorkspace();
                  }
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
            if (this.vm.showPreview && this.canShowDetailPane()) {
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
        // P2-30：任一页内模态层打开时，背景主界面整体禁用（不可点击、不可获焦、Tab 不可达）；
        // 抽屉/快捷动作面板是它的兄弟节点，不受影响，关闭按钮仍可正常操作。
        .enabled(!this.isModalOpen())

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
            .focusable(false)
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
              onRevoke: async (): Promise<void> => {
                await this.revokeAuthorizationFromSheet();
              },
            })
          }
          .id(SCOPE_SHEET_FOCUS_ID)
          .focusable(true)
          .focusOnTouch(true)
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
            .focusable(false)
            .onClick(() => {
              this.closeSettingsSheet();
            })

          Column() {
            LauncherSettingsSheet({
              sheetWidth: this.settingsSheetWidth(),
              frecencyEnabled: this.vm.frecencyEnabled,
              onToggleFrecency: (enabled: boolean) => {
                if (!this.disposed && this.vm.frecencyEnabled !== enabled) {
                  this.vm.toggleFrecencyEnabled();
                }
              },
              onClearFrecency: () => {
                if (!this.disposed) {
                  this.vm.clearFrecencyHistory();
                  this.showToast('已清除常用度记录');
                }
              },
              onClose: () => {
                this.closeSettingsSheet();
              }
            })
          }
          .id(SETTINGS_SHEET_FOCUS_ID)
          .focusable(true)
          .focusOnTouch(true)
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
            .focusable(false)
            .onClick(() => {
              this.closeHelpSheet();
            })

          Column() {
            HelpGuideSheet({
              sheetWidth: this.helpSheetWidth(),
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
          .id(HELP_SHEET_FOCUS_ID)
          .focusable(true)
          .focusOnTouch(true)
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
