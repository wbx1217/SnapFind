import { common } from '@kit.AbilityKit';
import { FileMeta, SearchHit } from 'libfilesearch.so';
import {
  KIND_ALL,
  KIND_FOLDER,
  SEARCH_MODE_PRIMARY,
  SEARCH_MODE_SIMILAR_ONLY,
  SortOrder
} from '../common/constants/SearchKinds';
import {
  QueryToken,
  composeFullQuery,
  extractCompletedTokens,
  hasStrictLiteralToken,
  upsertFacetToken
} from '../domain/QueryTokens';
import {
  QUICK_MAX_HITS,
  QuickVisualPhase,
  ReinvokeDecision,
  buildHandoffPayload,
  computeWindowHeightVp,
  resolveVisualPhase
} from '../domain/QuickSessionState';
import { SearchSeqGate } from '../domain/SearchSeqGate';
import { SearchRepository } from '../data/repository/SearchRepository';
import { FileActionService, TrashResult } from '../data/service/FileActionService';
import { QuickLauncherCoordinator } from '../data/service/QuickLauncherCoordinator';

export interface QuickActionItem {
  readonly key: string;
  readonly label: string;
  readonly shortcut: string;
  readonly icon: Resource;
  readonly danger?: boolean;
}

const QUICK_FILE_ACTIONS: QuickActionItem[] = [
  { key: 'open', label: '打开', shortcut: 'Enter', icon: $r('sys.symbol.arrow_up_right') },
  { key: 'preview', label: '快速预览', shortcut: 'Ctrl+P', icon: $r('sys.symbol.eye') },
  { key: 'copyFile', label: '复制', shortcut: 'Ctrl+C', icon: $r('sys.symbol.doc_text_on_doc_text') },
  { key: 'locate', label: '打开所在目录', shortcut: '', icon: $r('sys.symbol.folder') },
  { key: 'copyPath', label: '复制路径', shortcut: 'Ctrl+Shift+C', icon: $r('sys.symbol.link') },
  { key: 'copyName', label: '复制文件名', shortcut: '', icon: $r('sys.symbol.text_clipboard') },
  { key: 'delete', label: '删除', shortcut: '', icon: $r('sys.symbol.trash'), danger: true }
];

const QUICK_FOLDER_ACTIONS: QuickActionItem[] = [
  { key: 'open', label: '打开', shortcut: 'Enter', icon: $r('sys.symbol.folder') },
  { key: 'copyFile', label: '复制', shortcut: 'Ctrl+C', icon: $r('sys.symbol.doc_text_on_doc_text') },
  { key: 'locate', label: '打开所在目录', shortcut: '', icon: $r('sys.symbol.folder') },
  { key: 'copyPath', label: '复制路径', shortcut: 'Ctrl+Shift+C', icon: $r('sys.symbol.link') },
  { key: 'copyName', label: '复制文件名', shortcut: '', icon: $r('sys.symbol.text_clipboard') },
  { key: 'delete', label: '删除', shortcut: '', icon: $r('sys.symbol.trash'), danger: true }
];

/** 输入防抖：避免逐字符击键触发大量异步搜索/取消。 */
const QUICK_SEARCH_DEBOUNCE_MS: number = 80;
/** 页面已处理 Enter 后，抑制紧随其后的 TextInput.onSubmit 的时间窗。 */
const SUBMIT_SUPPRESS_MS: number = 400;
/** IME 组字刚上屏后，忽略 onSubmit 的时间窗（避免候选上屏 Enter 误开文件）。 */
const IME_COMMIT_SUPPRESS_MS: number = 300;
/** 组字刚结束时的 Enter 根键处理护栏（设备事件顺序需真机复核）。 */
const IME_ENTER_GUARD_MS: number = 120;

/**
 * 全局快速搜索窗 ViewModel（纯 ArkUI V2 @ObservedV2）。
 *
 * 复用 QueryTokens / SearchSeqGate / SearchRepository / FileActionService，
 * 负责零态/空态/结果态切换、精确为空时自动回退相似结果、以及窗口动态高度同步。
 *
 * 并发约定：所有交互搜索走 `SearchRepository.searchAsync(..., seq, lane=1)`，
 * 快搜独占 quick lane（主窗 lane=0），不再因跨窗口共享取消水位线互相取消。
 */
@ObservedV2
export class QuickSearchViewModel {
  @Trace query: string = '';
  @Trace tokens: QueryToken[] = [];
  @Trace typeMask: number = KIND_ALL;
  @Trace hits: SearchHit[] = [];
  @Trace totalMatched: number = 0;
  @Trace isSimilarFallback: boolean = false;
  @Trace selectedIndex: number = 0;
  @Trace visualPhase: QuickVisualPhase = 'zero';
  /** 防抖或在途查询期间为 true：旧命中可暂留显示，但一切动作（打开/复制/删除/菜单/移交）必须被忽略。 */
  @Trace searchPending: boolean = false;
  @Trace actionMenuOpen: boolean = false;
  @Trace actionMenuIndex: number = 0;
  @Trace toastText: string = '';

  imeComposing: boolean = false;
  private lastOpenAt: number = 0;
  private submitHandledAt: number = 0;
  private compositionEndedAt: number = 0;
  private searchTimer: number = -1;
  private foregroundTrimTimer: number = -1;
  private seqGate: SearchSeqGate = new SearchSeqGate();
  private toastTimer: number = -1;
  private deleteConfirmOpen: boolean = false;
  private pendingDeleteItem: SearchHit | null = null;
  /** 防误触标记：用户通过 ↑↓ 或鼠标悬停移动过选中行时为 true，期间后台静默增量刷新不替换当前 7 条结果。 */
  private userMovedSelection: boolean = false;
  /** 原生右键菜单（QuickResultRow.bindContextMenu）打开计数，打开期间同样禁止后台静默替换列表。 */
  private nativeContextMenuCount: number = 0;
  private onSelectAllCb: (() => void) | null = null;
  private onFocusInputCb: (() => void) | null = null;
  private onRequestDeleteConfirmCb: ((item: SearchHit) => void) | null = null;
  private onCloseDeleteConfirmCb: (() => void) | null = null;

  bindViewCallbacks(
    onFocusInput: (() => void) | null,
    onSelectAll: (() => void) | null,
    onRequestDeleteConfirm: ((item: SearchHit) => void) | null = null,
    onCloseDeleteConfirm: (() => void) | null = null
  ): void {
    this.onFocusInputCb = onFocusInput;
    this.onSelectAllCb = onSelectAll;
    this.onRequestDeleteConfirmCb = onRequestDeleteConfirm;
    this.onCloseDeleteConfirmCb = onCloseDeleteConfirm;
  }

  hasInput(): boolean {
    return this.query.trim().length > 0 || this.tokens.length > 0;
  }

  getSelectedHit(): SearchHit | null {
    if (this.hits.length === 0) {
      return null;
    }
    const idx = Math.max(0, Math.min(this.selectedIndex, this.hits.length - 1));
    return this.hits[idx];
  }

  getActiveActions(): QuickActionItem[] {
    const hit = this.getSelectedHit();
    if (!hit) {
      return [];
    }
    return (hit.kind & KIND_FOLDER) !== 0 ? QUICK_FOLDER_ACTIONS : QUICK_FILE_ACTIONS;
  }

  // ---------------------------------------------------------------------------
  // Enter / IME 提交抑制（P1-12）
  // ---------------------------------------------------------------------------

  /** 页面根键处理已消费本次 Enter（打开/动作/移交）时调用，阻止随后 TextInput.onSubmit 再次打开。 */
  markSubmitHandled(): void {
    this.submitHandledAt = Date.now();
  }

  /** IME 组字上屏结束时记录时间戳；上屏 Enter 产生的 onSubmit / 根键处理都需忽略。 */
  noteCompositionEnd(): void {
    const now = Date.now();
    this.compositionEndedAt = now;
    this.submitHandledAt = now;
  }

  /** 组字刚结束后的短窗内，根键处理不应把同一 Enter 当作打开/执行动作。 */
  isImeCommitGuardActive(): boolean {
    return this.compositionEndedAt > 0 && Date.now() - this.compositionEndedAt <= IME_ENTER_GUARD_MS;
  }

  /**
   * TextInput.onSubmit 是否应被忽略：
   * - 动作菜单 / 删除确认框仍打开（不能靠菜单关闭后的状态判断）；
   * - 新查询尚在防抖/在途（旧命中不可当作当前结果打开）；
   * - 页面刚处理过 Enter（打开/动作/Ctrl+Enter 移交）；
   * - IME 仍在组字（previewText 尚未清空）或组字刚上屏；
   */
  shouldSuppressSubmit(): boolean {
    const now = Date.now();
    if (this.imeComposing || this.actionMenuOpen || this.deleteConfirmOpen || this.searchPending) {
      return true;
    }
    if (this.submitHandledAt > 0 && now - this.submitHandledAt <= SUBMIT_SUPPRESS_MS) {
      return true;
    }
    if (this.compositionEndedAt > 0 && now - this.compositionEndedAt <= IME_COMMIT_SUPPRESS_MS) {
      return true;
    }
    return false;
  }

  /** 当前是否有用户查询变更处于防抖/在途阶段（此时旧命中不可操作）。 */
  isSearchPending(): boolean {
    return this.searchPending;
  }

  // ---------------------------------------------------------------------------
  // 会话与输入
  // ---------------------------------------------------------------------------

  onActivated(decision: ReinvokeDecision, cacheStale: boolean = false, revisionDirty: boolean = false): void {
    this.cancelForegroundTrim();
    this.userMovedSelection = false;
    this.nativeContextMenuCount = 0;
    this.closeActionMenu();
    if (this.deleteConfirmOpen) {
      // 窗口被隐藏/重新唤起时清理悬挂的删除确认态，并让视图层关闭可能残留的弹窗。
      this.cancelPendingDelete();
      if (this.onCloseDeleteConfirmCb) {
        this.onCloseDeleteConfirmCb();
      }
    }
    if (decision === 'reset') {
      this.resetToZero();
    } else if (cacheStale) {
      // 主窗索引作用域已变化（范围应用/清空/撤权）：隐藏期间保留的命中不再可信。
      // 不丢用户的 query / tokens / typeMask；清空旧命中并按当前查询立即重跑；无输入则回零态。
      this.revalidateForStaleScope();
      if (decision === 'keep_and_select' && this.hasInput() && this.onSelectAllCb) {
        this.onSelectAllCb();
      }
    } else {
      // 若隐藏前有防抖/在途查询尚未落定，重新唤起时重排一次，避免 pending 悬挂或旧结果长期可操作。
      if (this.searchPending) {
        if (this.hasInput()) {
          this.scheduleSearch();
        } else {
          this.applyZeroState();
        }
      } else if (revisionDirty && this.hasInput()) {
        // 隐藏期间索引修订号发生变化（10s 记忆窗内重新唤起）：静默补查一次，同步最新文件状态。
        this.startSearch(true);
      }
      this.syncWindowHeight();
      if (decision === 'keep_and_select' && this.onSelectAllCb) {
        this.onSelectAllCb();
      }
    }
    if (this.onFocusInputCb) {
      this.onFocusInputCb();
    }
  }

  /**
   * 作用域变化后的缓存重建：
   * - 旧命中可能属于已撤权/已清空的索引，立即清空（同时推进门禁作废在途旧响应）；
   * - 保留当前 query / tokens / typeMask，立即按当前查询重跑，不等 80ms 防抖；
   * - 运行期间 searchPending=true，旧命中动作/菜单/打开仍被门禁拦截；Ctrl+Enter 移交仍可用；
   * - 无输入时回零态（不残留任何旧命中）。
   */
  private revalidateForStaleScope(): void {
    const hadInput: boolean = this.hasInput();
    this.cancelScheduledSearch();
    if (!hadInput) {
      this.resetToZero();
      return;
    }
    this.seqGate.invalidate();
    this.hits = [];
    this.totalMatched = 0;
    this.isSimilarFallback = false;
    this.selectedIndex = 0;
    this.userMovedSelection = false;
    this.searchPending = true;
    // 旧结果已不可信且新结果未到：保持展开区不塌缩；页面在 searchPending 时显示“正在搜索…”，不误报未找到。
    this.visualPhase = 'empty';
    this.syncWindowHeight();
    this.startSearch();
  }

  resetToZero(): void {
    this.cancelScheduledSearch();
    this.query = '';
    this.tokens = [];
    this.typeMask = KIND_ALL;
    this.applyZeroState();
  }

  private applyZeroState(): void {
    this.cancelScheduledSearch();
    this.cancelForegroundTrim();
    this.seqGate.invalidate();
    this.searchPending = false;
    this.hits = [];
    this.totalMatched = 0;
    this.isSimilarFallback = false;
    this.selectedIndex = 0;
    this.userMovedSelection = false;
    this.visualPhase = 'zero';
    this.syncWindowHeight();
  }

  onInputChange(nextText: string): void {
    if (!this.imeComposing) {
      const extracted = extractCompletedTokens(nextText, false);
      if (extracted.tokens.length > 0) {
        let merged: QueryToken[] = this.tokens.slice();
        for (let i = 0; i < extracted.tokens.length; i++) {
          const cand: QueryToken = extracted.tokens[i];
          // 与主窗一致：同 facet 唯一替换（P2-08），避免 size:/dm:/kind: 多个胶囊叠加成矛盾条件。
          merged = upsertFacetToken(merged, cand, cand.facet);
        }
        this.tokens = merged;
        this.query = extracted.rest;
      } else {
        this.query = nextText;
      }
    } else {
      this.query = nextText;
    }

    this.selectedIndex = 0;
    this.userMovedSelection = false;
    this.closeActionMenu();
    this.scheduleSearch();
  }

  removeToken(id: string): void {
    this.tokens = this.tokens.filter((t: QueryToken) => t.id !== id);
    this.selectedIndex = 0;
    this.userMovedSelection = false;
    this.closeActionMenu();
    this.scheduleSearch();
  }

  popLastToken(): boolean {
    if (this.tokens.length === 0) {
      return false;
    }
    this.tokens = this.tokens.slice(0, this.tokens.length - 1);
    this.selectedIndex = 0;
    this.userMovedSelection = false;
    this.closeActionMenu();
    this.scheduleSearch();
    return true;
  }

  selectScope(mask: number): void {
    if (this.typeMask === mask) {
      return;
    }
    this.typeMask = mask;
    this.selectedIndex = 0;
    this.userMovedSelection = false;
    this.closeActionMenu();
    this.scheduleSearch();
  }

  hoverSelect(idx: number): void {
    if (this.searchPending || idx < 0 || idx >= this.hits.length) {
      return;
    }
    if (idx !== this.selectedIndex) {
      this.selectedIndex = idx;
      this.userMovedSelection = true;
    } else if (idx > 0) {
      this.userMovedSelection = true;
    }
  }

  moveSelection(delta: number): void {
    if (this.searchPending) {
      return;
    }
    if (this.actionMenuOpen) {
      const actions = this.getActiveActions();
      if (actions.length > 0) {
        this.actionMenuIndex = (this.actionMenuIndex + delta + actions.length) % actions.length;
      }
      return;
    }
    if (this.hits.length === 0) {
      return;
    }
    this.selectedIndex = (this.selectedIndex + delta + this.hits.length) % this.hits.length;
    this.userMovedSelection = true;
  }

  openActionMenu(): void {
    if (this.hits.length === 0 || this.actionMenuOpen || this.deleteConfirmOpen || this.searchPending) {
      return;
    }
    this.actionMenuIndex = 0;
    this.actionMenuOpen = true;
    QuickLauncherCoordinator.holdDismiss();
  }

  closeActionMenu(): void {
    if (!this.actionMenuOpen) {
      return;
    }
    this.actionMenuOpen = false;
    QuickLauncherCoordinator.releaseDismiss();
  }

  toggleActionMenu(): void {
    if (this.actionMenuOpen) {
      this.closeActionMenu();
    } else {
      this.openActionMenu();
    }
  }

  // ---------------------------------------------------------------------------
  // 搜索：防抖、quick lane、错误保留旧结果
  // ---------------------------------------------------------------------------

  private cancelScheduledSearch(): void {
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
  }

  private cancelForegroundTrim(): void {
    if (this.foregroundTrimTimer >= 0) {
      clearTimeout(this.foregroundTrimTimer);
      this.foregroundTrimTimer = -1;
    }
  }

  /** 快搜结果落定后 3 秒无新击键且快搜仍可见时卸下只读 mmap 干净页，压低前台常驻 RSS（保留收窄缓存）。 */
  private scheduleForegroundTrim(): void {
    this.cancelForegroundTrim();
    this.foregroundTrimTimer = setTimeout(() => {
      this.foregroundTrimTimer = -1;
      if (this.searchPending || this.searchTimer >= 0 || !QuickLauncherCoordinator.isQuickVisible()) {
        return;
      }
      SearchRepository.trimMmapPages();
    }, 3_000);
  }

  private scheduleSearch(): void {
    this.cancelScheduledSearch();
    this.cancelForegroundTrim();
    // 立即推进门禁（不等 80ms 防抖结束）：此前已发出的在途响应从此刻起全部过期，
    // 避免「旧请求在新查询防抖窗口内返回并回填旧命中」。
    this.seqGate.invalidate();
    if (!this.hasInput()) {
      this.applyZeroState();
      return;
    }
    this.searchPending = true;
    this.searchTimer = setTimeout(() => {
      this.searchTimer = -1;
      this.startSearch();
    }, QUICK_SEARCH_DEBOUNCE_MS);
  }

  setNativeContextMenuOpen(open: boolean): void {
    if (open) {
      this.nativeContextMenuCount += 1;
    } else {
      this.nativeContextMenuCount = Math.max(0, this.nativeContextMenuCount - 1);
    }
  }

  /**
   * 后台静默增量刷新导致索引修订号变化时由 QuickLauncherCoordinator 回调：
   * - 零态（无输入）直接忽略；
   * - 防误触保护：用户正在选行（↑↓ / 悬停切行）、打开了动作菜单/原生右键菜单/删除确认弹窗、IME 组字中或已有查询在途时，
   *   锁定当前 7 条结果不动，避免结果跳动导致 Enter 误开错文件；
   * - 否则静默重跑当前查询，把最新新增/改名/删除同步到当前命中列表。
   */
  onIndexRevisionChanged(): void {
    if (!this.hasInput()) {
      return;
    }
    if (this.isSilentRefreshBlocked() || this.searchPending) {
      return;
    }
    this.startSearch(true);
  }

  private isSilentRefreshBlocked(): boolean {
    return this.userMovedSelection ||
      this.actionMenuOpen ||
      this.nativeContextMenuCount > 0 ||
      this.deleteConfirmOpen ||
      this.imeComposing;
  }

  private async startSearch(silent: boolean = false): Promise<void> {
    this.cancelForegroundTrim();
    if (!this.hasInput()) {
      if (!silent) {
        this.applyZeroState();
      }
      return;
    }
    const seq: number = this.seqGate.nextSeq();
    const fullQuery: string = composeFullQuery(this.tokens, this.query);

    try {
      const primaryRes = await SearchRepository.searchAsync(
        fullQuery,
        this.typeMask,
        QUICK_MAX_HITS,
        SortOrder.defaultOrder(),
        [],
        SEARCH_MODE_PRIMARY,
        seq,
        1
      );
      if (!this.seqGate.shouldApply(seq, Boolean(primaryRes.cancelled))) {
        // 过期响应（有新查询接管）直接丢弃，由新查询继续持有 pending。
        // 若仍是当前最新请求却被取消（quick 独占 lane 1 理论上不会发生）：不能拿旧命中冒充当前结果，
        // 清空旧结果并解除 pending，避免旧目标在新查询文本下仍可操作。
        if (!silent && seq === this.seqGate.currentSeq()) {
          this.applyResults([], 0, false);
        }
        return;
      }
      if (silent && this.isSilentRefreshBlocked()) {
        return;
      }
      if (primaryRes.hits.length > 0) {
        this.applyResults(primaryRes.hits, primaryRes.totalMatched, false);
        return;
      }

      // 精确命中为空且非严格字面模式时，自动回退相似结果（同样走 quick lane）。
      if (!hasStrictLiteralToken(fullQuery)) {
        const similarRes = await SearchRepository.searchAsync(
          fullQuery,
          this.typeMask,
          QUICK_MAX_HITS,
          SortOrder.defaultOrder(),
          [],
          SEARCH_MODE_SIMILAR_ONLY,
          seq,
          1
        );
        if (!this.seqGate.shouldApply(seq, Boolean(similarRes.cancelled))) {
          if (!silent && seq === this.seqGate.currentSeq()) {
            this.applyResults([], 0, false);
          }
          return;
        }
        if (silent && this.isSilentRefreshBlocked()) {
          return;
        }
        if (similarRes.hits.length > 0) {
          this.applyResults(similarRes.hits, similarRes.totalMatched, true);
          return;
        }
      }

      this.applyResults([], 0, false);
    } catch (_err) {
      // 仓储层现在失败即 reject（不再伪装成空结果）：保留上一次命中，只提示、不转圈、不自动重试。
      if (!silent && seq === this.seqGate.currentSeq()) {
        this.searchPending = false;
        this.showToast('搜索失败，请稍后重试');
      }
    }
  }

  private applyResults(rawHits: SearchHit[], total: number, similarFallback: boolean): void {
    // shouldApply 已保证这是当前查询的结果；落定后解除 pending，命中立即可操作。
    this.searchPending = false;
    const hydrated: SearchHit[] = this.hydrateVisibleHits(rawHits);
    const removedCount: number = rawHits.length - hydrated.length;
    const adjustedTotal: number = Math.max(hydrated.length, total - removedCount);
    this.hits = hydrated;
    this.totalMatched = adjustedTotal;
    this.isSimilarFallback = similarFallback;
    // 新结果一律回到首项：防抖期间悬停/点击可能动过旧列表的 selectedIndex，不能把它带到新命中上。
    this.selectedIndex = 0;
    this.visualPhase = resolveVisualPhase(this.hasInput(), hydrated.length);
    this.syncWindowHeight();
    this.scheduleForegroundTrim();
  }

  /**
   * 视口水合：补齐 size/mtime；
   * 若水合发现 `notFound`（文件/目录已被外部删除），从本次快搜结果中剔除该项，
   * 删除目录时同时剔除同批命中中位于其子树下的项，并通知主窗同步移除。
   */
  private hydrateVisibleHits(rawHits: SearchHit[]): SearchHit[] {
    const needPaths: string[] = [];
    for (let i = 0; i < rawHits.length; i++) {
      if (!rawHits[i].verified && !rawHits[i].failed) {
        needPaths.push(rawHits[i].path);
      }
    }
    if (needPaths.length === 0) {
      return rawHits;
    }
    const metas: FileMeta[] = SearchRepository.hydratePaths(needPaths);
    if (metas.length === 0) {
      return rawHits;
    }
    const metaMap: Map<string, FileMeta> = new Map<string, FileMeta>();
    for (let i = 0; i < metas.length; i++) {
      metaMap.set(metas[i].path, metas[i]);
    }
    const notFoundPaths: string[] = [];
    for (let i = 0; i < metas.length; i++) {
      if (metas[i].notFound) {
        notFoundPaths.push(metas[i].path);
      }
    }
    const merged: SearchHit[] = [];
    for (let i = 0; i < rawHits.length; i++) {
      const h = rawHits[i];
      const m = metaMap.get(h.path);
      if (m !== undefined) {
        if (m.notFound) {
          continue;
        }
        merged.push({
          name: h.name,
          path: h.path,
          kind: h.kind,
          size: m.size,
          mtime: m.mtime,
          verified: m.verified,
          failed: m.failed,
          ranges: h.ranges
        });
      } else {
        merged.push(h);
      }
    }
    if (notFoundPaths.length === 0) {
      return merged;
    }

    // 计算失效目录前缀（若 notFound 项是目录，则同批命中里其子孙也一并剔除）。
    const dirPrefixes: string[] = [];
    for (let i = 0; i < rawHits.length; i++) {
      const h = rawHits[i];
      for (let j = 0; j < notFoundPaths.length; j++) {
        if (h.path === notFoundPaths[j] && (h.kind & KIND_FOLDER) !== 0) {
          dirPrefixes.push(`${h.path.replace(/\/+$/, '')}/`);
        }
      }
    }
    let filtered: SearchHit[] = merged;
    if (dirPrefixes.length > 0) {
      filtered = merged.filter((h: SearchHit): boolean => {
        for (let i = 0; i < dirPrefixes.length; i++) {
          if (h.path.startsWith(dirPrefixes[i])) {
            return false;
          }
        }
        return true;
      });
    }
    // 让主窗/Treemap 与引擎 Overlay 的移除保持一致。
    for (let i = 0; i < notFoundPaths.length; i++) {
      let isDir: boolean = false;
      for (let j = 0; j < rawHits.length; j++) {
        if (rawHits[j].path === notFoundPaths[i]) {
          isDir = (rawHits[j].kind & KIND_FOLDER) !== 0;
          break;
        }
      }
      QuickLauncherCoordinator.notifyPathRemoved(notFoundPaths[i], isDir);
    }
    return filtered;
  }

  private syncWindowHeight(): void {
    const maxHeightVp: number = QuickLauncherCoordinator.getQuickMaxHeightVp();
    const targetVp: number = computeWindowHeightVp(
      this.visualPhase,
      this.hits.length,
      this.isSimilarFallback,
      maxHeightVp
    );
    QuickLauncherCoordinator.resizeQuickWindow(targetVp, false);
  }

  // ---------------------------------------------------------------------------
  // 动作与删除确认
  // ---------------------------------------------------------------------------

  async executeAction(ctx: common.UIAbilityContext | undefined, actionKey: string): Promise<void> {
    if (this.searchPending) {
      return;
    }
    const item = this.getSelectedHit();
    if (!item) {
      return;
    }
    await this.executeActionForItem(ctx, item, actionKey);
  }

  /**
   * 对指定命中项执行动作：
   * - 打开/定位/预览/分享统一使用主工作台 Context（EntryAbility），防止系统「无可用打开方式」等弹窗被截断在迷你快速搜索窗内；
   * - 打开/定位先收起快速搜索窗再拉起目标应用；
   * - 删除必须先经视图层二次确认（AlertDialogV2），确认前不调用 moveToTrash。
   */
  async executeActionForItem(
    ctx: common.UIAbilityContext | undefined,
    item: SearchHit,
    actionKey: string
  ): Promise<void> {
    if (this.deleteConfirmOpen || this.searchPending) {
      return;
    }
    this.markSubmitHandled();
    if (actionKey === 'delete') {
      // 先申请确认弹窗的 dismiss hold，再关闭动作菜单，保证 hold 计数不出现 0 窗口。
      this.requestDelete(item);
      this.closeActionMenu();
      return;
    }
    this.closeActionMenu();
    const isFolder = (item.kind & KIND_FOLDER) !== 0;
    const actionCtx: common.UIAbilityContext | undefined =
      QuickLauncherCoordinator.getMainContext() ?? ctx;

    if (actionKey === 'open') {
      const now = Date.now();
      if (now - this.lastOpenAt < 400) {
        return;
      }
      this.lastOpenAt = now;
      if (item.failed || !FileActionService.fileExists(item.path)) {
        this.showToast(isFolder ? '文件夹不存在，可能已被移动或删除' : '文件不存在，可能已被移动或删除');
        return;
      }
      QuickLauncherCoordinator.hideQuickSearch('executed');
      if (actionCtx) {
        await FileActionService.openFile(actionCtx, item.path, isFolder);
      }
    } else if (actionKey === 'preview') {
      if (isFolder) {
        return;
      }
      if (item.failed || !FileActionService.fileExists(item.path)) {
        this.showToast('文件不存在，可能已被移动或删除');
        return;
      }
      if (actionCtx) {
        QuickLauncherCoordinator.holdDismiss();
        try {
          const ok = await FileActionService.previewFile(actionCtx, item.path, item.name);
          if (!ok) {
            this.showToast('当前文件不支持快速预览');
          }
        } finally {
          QuickLauncherCoordinator.releaseDismiss();
        }
      }
    } else if (actionKey === 'copyFile') {
      const msg = await FileActionService.copyFileWithMessage(item.path, isFolder, item.failed);
      this.showToast(msg);
    } else if (actionKey === 'locate') {
      if (item.failed || !FileActionService.fileExists(item.path)) {
        this.showToast(isFolder ? '文件夹不存在，可能已被移动或删除' : '文件不存在，可能已被移动或删除');
        return;
      }
      QuickLauncherCoordinator.hideQuickSearch('executed');
      if (actionCtx) {
        await FileActionService.locateParent(actionCtx, item.path, isFolder);
      }
    } else if (actionKey === 'copyPath') {
      const ok = await FileActionService.copyPath(item.path);
      this.showToast(ok ? '已复制路径' : '复制路径失败');
    } else if (actionKey === 'copyName') {
      const ok = await FileActionService.copyPath(item.name);
      this.showToast(ok ? '已复制文件名' : '复制失败');
    } else if (actionKey === 'share') {
      if (isFolder) {
        return;
      }
      if (item.failed || !FileActionService.fileExists(item.path)) {
        this.showToast('文件不存在，可能已被移动或删除');
        return;
      }
      QuickLauncherCoordinator.hideQuickSearch('executed');
      if (actionCtx) {
        await FileActionService.shareFile(actionCtx, item.path, item.name);
      }
    }
  }

  isDeleteConfirmOpen(): boolean {
    return this.deleteConfirmOpen;
  }

  private requestDelete(item: SearchHit): void {
    if (this.deleteConfirmOpen) {
      return;
    }
    this.deleteConfirmOpen = true;
    this.pendingDeleteItem = item;
    QuickLauncherCoordinator.holdDismiss();
    if (this.onRequestDeleteConfirmCb) {
      this.onRequestDeleteConfirmCb(item);
    } else {
      // 没有视图层可承载确认框时绝不能静默删除：直接取消并释放 hold。
      this.cancelPendingDelete();
    }
  }

  /** 取消删除（点取消、点遮罩、按返回键或窗口被重新唤起）：不做任何删除，释放 dismiss hold。 */
  cancelPendingDelete(): void {
    this.pendingDeleteItem = null;
    if (!this.deleteConfirmOpen) {
      return;
    }
    this.deleteConfirmOpen = false;
    QuickLauncherCoordinator.releaseDismiss();
  }

  /**
   * 用户点击确认后调用：先释放弹窗 hold、取出目标，再执行移入回收站。
   * itemOverride 由视图层携带其确认框展示的目标，确保即便系统先触发 onDidDisappear（取消路径）
   * 也不会丢失本次已确认的目标。
   */
  async confirmPendingDelete(itemOverride: SearchHit | null = null): Promise<void> {
    const item: SearchHit | null = itemOverride !== null ? itemOverride : this.pendingDeleteItem;
    this.pendingDeleteItem = null;
    if (this.deleteConfirmOpen) {
      this.deleteConfirmOpen = false;
      QuickLauncherCoordinator.releaseDismiss();
    }
    if (item === null) {
      return;
    }
    await this.performDelete(item);
  }

  private async performDelete(item: SearchHit): Promise<void> {
    const isFolder = (item.kind & KIND_FOLDER) !== 0;
    let res: TrashResult = 'failed';
    try {
      res = await FileActionService.moveToTrash(item.path);
    } catch (_err) {
      res = 'failed';
    }
    if (res === 'ok') {
      this.finalizeDeletedPath(item.path, isFolder);
      this.showToast(isFolder ? '已将文件夹及其内容移入回收站' : '已移入回收站');
    } else if (res === 'not_found') {
      this.finalizeDeletedPath(item.path, isFolder);
      this.showToast(isFolder ? '文件夹已不存在，已从索引移除' : '文件已不存在，已从索引移除');
    } else if (res === 'no_permission') {
      this.showToast('缺少写入权限，无法移入回收站');
    } else if (res === 'unsupported') {
      this.showToast('当前设备暂不支持移入回收站');
    } else {
      this.showToast('移入回收站失败，文件可能被占用或已移动');
    }
  }

  /**
   * 删除/确认不存在落定后的统一收尾：
   * - 先推进门禁，再移除索引、当前命中与主窗副本；
   * - 若删除期间用户已输入新查询（防抖或在途），其响应可能基于删除前的索引快照，
   *   刚才已被门禁作废；此时重排一次，让当前查询在已移除索引上重新落定，避免刚删的行被旧响应“复活”。
   */
  private finalizeDeletedPath(path: string, isFolder: boolean): void {
    const hadPending: boolean = this.searchPending;
    this.seqGate.invalidate();
    SearchRepository.removeIndexedPath(path, isFolder);
    this.removeHitsForDeletedPath(path, isFolder);
    QuickLauncherCoordinator.notifyPathRemoved(path, isFolder);
    if (hadPending && this.hasInput()) {
      this.scheduleSearch();
    } else if (this.searchPending && !this.hasInput()) {
      this.applyZeroState();
    }
  }

  /** 从快搜当前命中中移除已删除路径；删除目录时按前缀一并移除其子树命中，避免残留幽灵行。 */
  private removeHitsForDeletedPath(path: string, isDir: boolean): void {
    const prefix: string = `${path.replace(/\/+$/, '')}/`;
    const remaining: SearchHit[] = [];
    for (let i = 0; i < this.hits.length; i++) {
      const h: SearchHit = this.hits[i];
      if (h.path === path) {
        continue;
      }
      if (isDir && h.path.startsWith(prefix)) {
        continue;
      }
      remaining.push(h);
    }
    const removedVisible: number = this.hits.length - remaining.length;
    this.hits = remaining;
    this.totalMatched = Math.max(remaining.length, this.totalMatched - Math.max(1, removedVisible));
    if (this.selectedIndex >= remaining.length) {
      this.selectedIndex = Math.max(0, remaining.length - 1);
    }
    this.visualPhase = resolveVisualPhase(this.hasInput(), remaining.length);
    this.syncWindowHeight();
  }

  handoffToMain(): void {
    // 移交载荷只依赖当前 query / tokens / typeMask，防抖或在途期间也必须可用（P2）。
    // 阻断 Ctrl+Enter 紧随其后的 TextInput.onSubmit 误触发打开文件；同时作废在途快搜请求与防抖。
    this.markSubmitHandled();
    this.cancelScheduledSearch();
    this.cancelForegroundTrim();
    this.seqGate.invalidate();
    this.searchPending = false;
    this.closeActionMenu();
    const payload = buildHandoffPayload(this.query, this.tokens, this.typeMask);
    QuickLauncherCoordinator.handoffToMain(payload);
  }

  showToast(text: string): void {
    if (this.toastTimer >= 0) {
      clearTimeout(this.toastTimer);
    }
    this.toastText = text;
    this.toastTimer = setTimeout(() => {
      this.toastText = '';
      this.toastTimer = -1;
    }, 1800);
  }

  destroy(): void {
    this.cancelScheduledSearch();
    this.cancelForegroundTrim();
    this.seqGate.invalidate();
    this.searchPending = false;
    if (this.toastTimer >= 0) {
      clearTimeout(this.toastTimer);
      this.toastTimer = -1;
    }
    this.closeActionMenu();
    this.cancelPendingDelete();
    this.onFocusInputCb = null;
    this.onSelectAllCb = null;
    this.onRequestDeleteConfirmCb = null;
    this.onCloseDeleteConfirmCb = null;
  }
}
