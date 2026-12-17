import { common } from '@kit.AbilityKit';
import { SearchHit } from 'libfilesearch.so';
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
  hasStrictLiteralToken
} from '../domain/QueryTokens';
import {
  QUICK_HEIGHT_ZERO_VP,
  QUICK_MAX_HITS,
  QuickVisualPhase,
  ReinvokeDecision,
  buildHandoffPayload,
  computeWindowHeightVp,
  resolveVisualPhase
} from '../domain/QuickSessionState';
import { SearchSeqGate } from '../domain/SearchSeqGate';
import { SearchRepository } from '../data/repository/SearchRepository';
import { FileActionService } from '../data/service/FileActionService';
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

/**
 * 全局快速搜索窗 ViewModel（纯 ArkUI V2 @ObservedV2）。
 *
 * 复用 QueryTokens / SearchSeqGate / SearchRepository / FileActionService，
 * 负责零态/空态/结果态切换、精确为空时自动回退相似结果、以及窗口动态高度同步。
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
  @Trace actionMenuOpen: boolean = false;
  @Trace actionMenuIndex: number = 0;
  @Trace toastText: string = '';

  imeComposing: boolean = false;
  private lastOpenAt: number = 0;
  private seqGate: SearchSeqGate = new SearchSeqGate();
  private toastTimer: number = -1;
  private onSelectAllCb: (() => void) | null = null;
  private onFocusInputCb: (() => void) | null = null;

  bindViewCallbacks(onFocusInput: (() => void) | null, onSelectAll: (() => void) | null): void {
    this.onFocusInputCb = onFocusInput;
    this.onSelectAllCb = onSelectAll;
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

  onActivated(decision: ReinvokeDecision): void {
    this.closeActionMenu();
    if (decision === 'reset') {
      this.resetToZero();
    } else if (decision === 'keep') {
      this.syncWindowHeight();
    } else if (this.onSelectAllCb) {
      this.syncWindowHeight();
      this.onSelectAllCb();
    }
    if (this.onFocusInputCb) {
      this.onFocusInputCb();
    }
  }

  resetToZero(): void {
    this.seqGate.nextSeq();
    this.query = '';
    this.tokens = [];
    this.typeMask = KIND_ALL;
    this.hits = [];
    this.totalMatched = 0;
    this.isSimilarFallback = false;
    this.selectedIndex = 0;
    this.visualPhase = 'zero';
    QuickLauncherCoordinator.resizeQuickWindow(QUICK_HEIGHT_ZERO_VP, false);
  }

  onInputChange(nextText: string): void {
    if (!this.imeComposing) {
      const extracted = extractCompletedTokens(nextText, false);
      if (extracted.tokens.length > 0) {
        const merged: QueryToken[] = this.tokens.slice();
        for (let i = 0; i < extracted.tokens.length; i++) {
          const cand: QueryToken = extracted.tokens[i];
          let exists = false;
          for (let j = 0; j < merged.length; j++) {
            if (merged[j].raw === cand.raw) {
              exists = true;
              break;
            }
          }
          if (!exists) {
            merged.push(cand);
          }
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
    this.closeActionMenu();
    this.runSearch();
  }

  removeToken(id: string): void {
    this.tokens = this.tokens.filter((t: QueryToken) => t.id !== id);
    this.selectedIndex = 0;
    this.runSearch();
  }

  popLastToken(): boolean {
    if (this.tokens.length === 0) {
      return false;
    }
    this.tokens = this.tokens.slice(0, this.tokens.length - 1);
    this.selectedIndex = 0;
    this.runSearch();
    return true;
  }

  selectScope(mask: number): void {
    if (this.typeMask === mask) {
      return;
    }
    this.typeMask = mask;
    this.selectedIndex = 0;
    this.closeActionMenu();
    this.runSearch();
  }

  moveSelection(delta: number): void {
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
  }

  openActionMenu(): void {
    if (this.hits.length === 0 || this.actionMenuOpen) {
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

  private runSearch(retryCount: number = 0): void {
    if (!this.hasInput()) {
      this.seqGate.nextSeq();
      this.hits = [];
      this.totalMatched = 0;
      this.isSimilarFallback = false;
      this.visualPhase = 'zero';
      this.syncWindowHeight();
      return;
    }

    const seq = this.seqGate.nextSeq();
    const fullQuery = composeFullQuery(this.tokens, this.query);

    SearchRepository.searchAsync(
      fullQuery,
      this.typeMask,
      QUICK_MAX_HITS,
      SortOrder.defaultOrder(),
      [],
      SEARCH_MODE_PRIMARY,
      seq
    ).then(async (primaryRes) => {
      if (Boolean(primaryRes.cancelled) && seq === this.seqGate.currentSeq() && retryCount < 1) {
        // 被主窗口后台轮询顶掉时自动重试一次，确保快搜不会停留在旧结果。
        this.runSearch(retryCount + 1);
        return;
      }
      if (!this.seqGate.shouldApply(seq, Boolean(primaryRes.cancelled))) {
        return;
      }
      if (primaryRes.hits.length > 0) {
        this.applyResults(primaryRes.hits, primaryRes.totalMatched, false);
        return;
      }

      // 精确命中为空且非严格字面模式时，自动回退相似结果
      if (!hasStrictLiteralToken(fullQuery)) {
        const similarRes = await SearchRepository.searchAsync(
          fullQuery,
          this.typeMask,
          QUICK_MAX_HITS,
          SortOrder.defaultOrder(),
          [],
          SEARCH_MODE_SIMILAR_ONLY,
          seq
        );
        if (Boolean(similarRes.cancelled) && seq === this.seqGate.currentSeq() && retryCount < 1) {
          this.runSearch(retryCount + 1);
          return;
        }
        if (!this.seqGate.shouldApply(seq, Boolean(similarRes.cancelled))) {
          return;
        }
        if (similarRes.hits.length > 0) {
          this.applyResults(similarRes.hits, similarRes.totalMatched, true);
          return;
        }
      }

      this.applyResults([], 0, false);
    });
  }

  private applyResults(rawHits: SearchHit[], total: number, similarFallback: boolean): void {
    const hydrated = this.hydrateVisibleHits(rawHits);
    this.hits = hydrated;
    this.totalMatched = total;
    this.isSimilarFallback = similarFallback;
    if (this.selectedIndex >= hydrated.length) {
      this.selectedIndex = 0;
    }
    this.visualPhase = resolveVisualPhase(this.hasInput(), hydrated.length);
    this.syncWindowHeight();
  }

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
    const metas = SearchRepository.hydratePaths(needPaths);
    if (metas.length === 0) {
      return rawHits;
    }
    const metaMap = new Map<string, number>();
    for (let i = 0; i < metas.length; i++) {
      metaMap.set(metas[i].path, i);
    }
    const merged: SearchHit[] = [];
    for (let i = 0; i < rawHits.length; i++) {
      const h = rawHits[i];
      const mIdx = metaMap.get(h.path);
      if (mIdx !== undefined) {
        const m = metas[mIdx];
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
    return merged;
  }

  private syncWindowHeight(): void {
    const targetVp = computeWindowHeightVp(this.visualPhase, this.hits.length, this.isSimilarFallback);
    QuickLauncherCoordinator.resizeQuickWindow(targetVp, false);
  }

  async executeAction(ctx: common.UIAbilityContext | undefined, actionKey: string): Promise<void> {
    const item = this.getSelectedHit();
    if (!item) {
      return;
    }
    await this.executeActionForItem(ctx, item, actionKey);
  }

  /**
   * 对指定命中项执行动作：
   * - 打开/定位/预览/分享统一使用主工作台 Context（EntryAbility），防止系统「无可用打开方式」等弹窗被截断在迷你快速搜索窗内；
   * - 打开/定位先收起快速搜索窗再拉起目标应用。
   */
  async executeActionForItem(
    ctx: common.UIAbilityContext | undefined,
    item: SearchHit,
    actionKey: string
  ): Promise<void> {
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
        this.showToast('文件不存在，可能已被移动或删除');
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
    } else if (actionKey === 'delete') {
      const res = await FileActionService.moveToTrash(item.path);
      if (res === 'ok') {
        SearchRepository.removeIndexedPath(item.path, isFolder);
        this.hits = this.hits.filter((h: SearchHit) => h.path !== item.path);
        this.totalMatched = Math.max(0, this.totalMatched - 1);
        if (this.selectedIndex >= this.hits.length) {
          this.selectedIndex = Math.max(0, this.hits.length - 1);
        }
        this.visualPhase = resolveVisualPhase(this.hasInput(), this.hits.length);
        this.syncWindowHeight();
        this.showToast('已移入回收站');
      } else {
        this.showToast('移入回收站失败');
      }
    }
  }

  handoffToMain(): void {
    // 阻断 Ctrl+Enter 紧随其后的 TextInput.onSubmit 误触发打开文件
    this.lastOpenAt = Date.now();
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
    if (this.toastTimer >= 0) {
      clearTimeout(this.toastTimer);
      this.toastTimer = -1;
    }
    this.closeActionMenu();
    this.onFocusInputCb = null;
    this.onSelectAllCb = null;
  }
}
