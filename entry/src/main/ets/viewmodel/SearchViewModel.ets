import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { EngineStatus, FileMeta, SearchHit } from 'libfilesearch.so';
import { DEFAULT_DISPLAY_COUNT, LOG_DOMAIN, LOG_TAG, HYDRATE_BUFFER, HYDRATE_MAX, MAX_RESULTS, PROGRESS_POLL_MS, RESCAN_MIN_INTERVAL_MS, SEARCH_DEBOUNCE_MS } from '../common/constants/AppConfig';
import {
  KIND_ALL,
  KIND_ARCHIVE,
  KIND_AUDIO,
  KIND_CODE,
  KIND_DOCUMENT,
  KIND_FOLDER,
  KIND_IMAGE,
  KIND_OTHER,
  KIND_VIDEO,
  SEARCH_MODE_PRIMARY,
  SEARCH_MODE_SIMILAR_ONLY,
  SORT_NAME,
  SORT_RELEVANCE,
  SortOrder,
} from '../common/constants/SearchKinds';
import { PreferenceStore } from '../data/repository/PreferenceStore';
import { SearchRepository } from '../data/repository/SearchRepository';
import { RootWatcherService } from '../data/service/RootWatcherService';
import { ResultItem } from '../data/model/ResultItem';
import { SearchSeqGate } from '../domain/SearchSeqGate';
import { HandoffPayload } from '../domain/QuickSessionState';
import { normalizeExtInput } from '../domain/ExtFilter';
import { extsMatchMask } from '../domain/ExtTable';
import { scanRootLabel, sortScanRoots } from '../common/util/FileKindIcon';
import { MERGE_DROP, MERGE_NEW, planMerge } from '../domain/ResultMerge';
import {
  composeFullQuery,
  extractCompletedTokens,
  hasPlainNameTerm,
  hasStrictLiteralToken,
  parseSingleToken,
  QueryToken,
  upsertFacetToken,
} from '../domain/QueryTokens';
import { ScanConfig } from '../domain/ScanConfig';
import { ScanRootManager } from '../domain/ScanRootManager';
import {
  emptyMultiSelect,
  MultiSelectState,
  reconcileMultiSelect,
  selectMultiRange,
  selectSinglePath,
  toggleMultiSelectPath
} from '../domain/MultiSelectModel';
import { pushRecentSearch, removeRecentSearch } from '../domain/RecentSearchHistory';
import { SimilarListModel, SimilarMappingInput, SimilarRowRef, SimilarSectionState } from '../domain/SimilarListModel';

/**
 * 页面状态与交互逻辑。UI 组件只依赖这里的响应式字段。
 *
 * V2 观察规则：@Local 只观察引用替换，普通类的属性变化不会驱动 UI。
 * 因此 UI 会读的字段必须逐个 @Trace，否则「已索引 N」这类数字不会刷新。
 */
@ObservedV2
export class SearchViewModel {
  @Trace query: string = '';
  @Trace activeMask: number = KIND_ALL;
  /**
   * 命名空间阶段是否在跑（readdir 建名字）。它结束即代表「索引可搜」。
   *
   * 与 `calibrating` 分开是冷启动体感的关键：命名空间 1.5~6.4 秒就建完，
   * 元数据要 18~38 秒。合成一个标志会让「重新扫描」在这 30 多秒里被禁用。
   */
  @Trace scanning: boolean = false;
  /** 元数据阶段是否仍在后台跑（逐条 stat 补 size/mtime）。 */
  @Trace calibrating: boolean = false;
  /** 本轮已 stat 过的条目数。 */
  @Trace metaDone: number = 0;
  /** 本轮元数据阶段的工作量上界。 */
  @Trace metaTotal: number = 0;
  @Trace indexedCount: number = 0;
  @Trace resultCount: number = 0;
  /** 本次搜索耗时（毫秒）。用户要能看到「搜索有多快」，而不是只能凭感觉。 */
  @Trace searchCostMs: number = 0;
  /** 上次扫描耗时（毫秒）。0 表示还没完成过一次扫描。 */
  @Trace scanCostMs: number = 0;
  @Trace authorized: boolean = false;
  /** 冷启动初始化（含持久化授权检查）是否已完成，避免已授权用户冷启动瞬间闪现「未授权」。 */
  @Trace initialized: boolean = false;
  @Trace authorizedPath: string = '';
  @Trace selectedCount: number = 0;
  /**
   * 「把列表滚回顶部」的信号。
   *
   * ViewModel 不持有 Scroller（那是渲染层的东西），只表达业务判断：
   * 用户主动改了搜索条件 → 结果集整个换掉，停在原位没有意义 → 令牌 +1；
   * 引擎推进（扫描增量、轮询重查）→ 令牌不动，列表原地保持。
   * 具体怎么滚由 ResultList 的 @Monitor 负责。
   */
  @Trace scrollResetToken: number = 0;
  /**
   * 当前结果集。整体替换即触发列表刷新，不再需要 IDataSource 与手动通知。
   *
   * 按 path 复用同一个 ResultItem：ranges 是 @Trace 字段，复用对象只改字段时，
   * Repeat 判定「item 没变」不重建节点，高亮仍由 V2 属性订阅刷新。
   */
  @Trace hits: ResultItem[] = [];

  /** 当前排序。切换会立刻重查并回顶（用户主动改条件，停在原位没有意义）。 */
  @Trace sortOrder: SortOrder = SortOrder.defaultOrder();

  /** 命中总数（不受显示数量截断）。状态栏显示「匹配 1247 个」用它。 */
  @Trace totalMatched: number = 0;

  /**
   * 列表里实际呈现多少条（用户在下拉框里选的 20/50/100/200）。
   *
   * 这是**渲染规模**，不是查询上限：Rust 始终按 MAX_RESULTS(=200) 返回，
   * 这里只决定把前多少条放进 `hits`。所以切换数量不需要重新查询，瞬间生效。
   */
  @Trace displayCount: number = DEFAULT_DISPLAY_COUNT;

  /** 上次扫描完成的时刻（毫秒时间戳）。状态栏「扫描时间」用它，0 = 还没扫过。 */
  @Trace lastScanAtMs: number = 0;

  /** 当前后缀过滤（已归一化，不含点、全小写）。空数组 = 不过滤。 */
  @Trace extFilter: string[] = [];

  /** 用户手动添加的自定义后缀（显示为可移除胶囊）。 */
  @Trace customExts: string[] = [];

  /** 当前选中的列表行路径与条目（供右侧快速预览栏联动）。 */
  @Trace selectedPath: string = '';
  @Trace selectedItem: ResultItem | null = null;
  /** 多选路径列表（至少包含 selectedPath，长度 > 1 时进入多选汇总态）。 */
  @Trace selectedPaths: string[] = [];
  private multiSelectAnchor: string = '';

  /** 右侧详情栏显隐控制。 */
  @Trace showPreview: boolean = true;

  /** 当前生效的索引目录列表（供左侧边栏展示）。 */
  @Trace scanRoots: string[] = [];
  /** 左侧「索引目录」单选过滤路径；空串表示搜索全部已索引目录。 */
  @Trace activeRootPath: string = '';

  /**
   * 列表首屏入场动效批次令牌：
   * - 仅在「空结果 → 首次出现结果」或「用户主动变更查询/分类/后缀/排序」时递增；
   * - 扫描期轮询增量更新不递增，避免列表每 500ms 重复闪烁。
   */
  @Trace animBatch: number = 0;
  @Trace animBatchAt: number = 0;
  private pendingBgRefreshTimer: number = -1;

  /** 上次后台校准耗时（ms），用于 hilog 诊断。 */
  @Trace calibrationCostMs: number = 0;

  /** 是否启用常用度（Frecency）加权排序。 */
  @Trace frecencyEnabled: boolean = true;
  /** 搜索框内已提交的语法条件 Token 胶囊（单数据源）。 */
  @Trace queryTokens: QueryToken[] = [];
  /** 中文输入法是否处于组合态（防止半截拼音误转 Token）。 */
  @Trace isComposingIme: boolean = false;
  /** 「相似结果」折叠行状态机。 */
  @Trace similarState: SimilarSectionState = 'hidden';
  /** 相似结果列表（仅在展开或主结果为 0 自动兜底时加载）。 */
  @Trace similarHits: ResultItem[] = [];
  /** 键盘光标是否停靠在「相似结果」折叠行上。 */
  @Trace similarFocused: boolean = false;
  /** 本次含元数据条件（size:/dm:）查询时后端元数据是否仍在校准中。 */
  @Trace queryCalibratingHint: boolean = false;
  /** 首次授权并完成首次扫描后递增，驱动界面自动弹出使用指南抽屉。 */
  @Trace onboardingGuideTrigger: number = 0;
  /** 最近有效搜索历史（仅记录回车或点击命中项时的词，最多 6 条）。 */
  @Trace recentSearches: string[] = [];
  private similarSeq: number = 0;
  /** 是否已经展示过首次使用指南（持久化在 PreferenceStore）。 */
  private onboardingGuideShown: boolean = false;
  /** 冷启动异步读盘完成前，用户是否已手动打开过使用指南。 */
  private userMarkedGuideShown: boolean = false;
  /** 本次会话启动时处于未授权态且尚未看过指南，待首次扫描完毕后触发。 */
  private pendingOnboardingGuide: boolean = false;

  private rootManager: ScanRootManager | null = null;
  private destroyed: boolean = false;
  private engineStarted: boolean = false;
  /** 应用沙箱缓存目录，供 Rust 侧读写索引快照。空串表示禁用快照。 */
  private cacheDir: string = '';
  /** 应用沙箱 files 目录，供 Rust 侧持久化 frecency.json。 */
  private filesDir: string = '';
  /** 上次真正提交给引擎的扫描参数，用于判断本次是否需要重扫。 */
  private appliedConfig: ScanConfig | null = null;
  private lastIndexedCount: number = -1;
  /** 上次看到的索引版本号：只看 count 会漏掉「改名 / 只改 mtime」这类净零变化。 */
  private lastRevision: number = -1;
  private progressTimer: number = -1;
  private searchTimer: number = -1;
  /** 引擎状态观察器：空间分布视图借同一条 500ms 轮询拿校准进度，不另起定时器。 */
  private statusListeners: ((status: EngineStatus) => void)[] = [];
  /** 本轮扫描的起始时刻；0 表示当前没有计时中的扫描。 */
  private scanStartedAt: number = 0;
  private scanCostRecorded: boolean = false;
  /** 本轮元数据校准的起始时刻；0 表示当前未在计时。 */
  private calibrationStartedAt: number = 0;
  /** 上次「重新扫描」的点击时刻，用于节流（0 = 从未点过）。 */
  private lastRescanAt: number = 0;
  /** 偏好持久化（显示数量、排序方式）。初始化前为 null。 */
  private prefs: PreferenceStore | null = null;
  /** 冷启动异步读盘完成前，用户是否已主动修改过显示数量或排序。 */
  private userSetDisplayCount: boolean = false;
  private userSetSortOrder: boolean = false;
  /** 授权流程并发去重锁，防止多入口同时拉起系统 Picker。 */
  private authInFlight: Promise<boolean> | null = null;
  /** 最近一次搜索的原始命中集（上限 MAX_RESULTS），切换显示条数时直接切片，免跨 NAPI 重查。 */
  private lastRawHits: SearchHit[] = [];
  /** 异步搜索序号门禁（Stale-while-revalidate）。 */
  private searchGate: SearchSeqGate = new SearchSeqGate();
  /** 顶层高频目录浅层监听器。 */
  private rootWatcher: RootWatcherService | null = null;

  /** 冷启动初始化：恢复偏好、校验持久化授权并在已授权时启动引擎扫描。 */
  async initialize(context: common.UIAbilityContext): Promise<void> {
    // 快照固定放沙箱 cacheDir：它是「可重建数据」，系统空间紧张时允许清理，
    // 清掉也只是下次启动慢一点，语义正好对得上。
    this.cacheDir = context.cacheDir;
    this.filesDir = context.filesDir;
    this.rootWatcher = new RootWatcherService(() => {
      if (!this.destroyed) {
        this.doSearch(false);
      }
    });

    // 先恢复用户偏好，再启动引擎：否则第一次查询会用错排序/数量，
    // 用户会看到列表闪一下再变。
    this.prefs = new PreferenceStore(context);
    const ok: boolean = await this.prefs.initialize();
    if (ok && !this.destroyed) {
      if (!this.userSetDisplayCount) {
        this.displayCount = await this.prefs.readDisplayCount(DEFAULT_DISPLAY_COUNT);
      }
      if (!this.userSetSortOrder) {
        this.sortOrder = await this.prefs.readSortOrder(SortOrder.defaultOrder());
      }
      this.frecencyEnabled = await this.prefs.readFrecencyEnabled(true);
      const persistedGuideShown: boolean = await this.prefs.readOnboardingGuideShown(false);
      this.onboardingGuideShown = this.userMarkedGuideShown || persistedGuideShown;
      if (this.userMarkedGuideShown && !persistedGuideShown) {
        this.prefs.saveOnboardingGuideShown(true);
      }
      this.recentSearches = await this.prefs.readRecentSearches();
      SearchRepository.setFrecencyEnabled(this.frecencyEnabled);
      if (this.userSetDisplayCount || this.userSetSortOrder) {
        this.persistPrefs();
      }
    }

    if (this.destroyed) {
      return;
    }
    this.rootManager = new ScanRootManager(context);
    await this.rootManager.initialize();
    if (this.destroyed || this.rootManager === null) {
      return;
    }
    this.syncSelection();
    this.initialized = true;
    if (!this.authorized) {
      if (!this.onboardingGuideShown) {
        this.pendingOnboardingGuide = true;
      }
      return;
    }
    this.applyScanConfig(false);
  }

  /** 标记首次使用指南已展示（自动弹出或用户手动打开时均调用），防止重复自动弹出。 */
  markOnboardingGuideShown(): void {
    this.userMarkedGuideShown = true;
    this.pendingOnboardingGuide = false;
    if (this.onboardingGuideShown) {
      return;
    }
    this.onboardingGuideShown = true;
    if (this.prefs !== null) {
      this.prefs.saveOnboardingGuideShown(true);
    }
  }

  /** 将当前或指定有效关键词记入最近搜索历史并持久化（仅在提交/打开结果时调用）。 */
  recordRecentSearch(raw?: string): void {
    const candidate: string = raw !== undefined ? raw : this.query;
    const next: string[] = pushRecentSearch(this.recentSearches, candidate);
    if (next.length === this.recentSearches.length &&
      next.every((v: string, idx: number): boolean => v === this.recentSearches[idx])) {
      return;
    }
    this.recentSearches = next;
    if (this.prefs !== null) {
      this.prefs.saveRecentSearches(next);
    }
  }

  /** 点击最近搜索胶囊：直接填入关键词并立即搜索。 */
  applyRecentSearch(term: string): void {
    this.query = term;
    this.recordRecentSearch(term);
    this.doSearch(true);
  }

  /** 删除单条最近搜索记录。 */
  removeRecentSearchItem(term: string): void {
    const next: string[] = removeRecentSearch(this.recentSearches, term);
    this.recentSearches = next;
    if (this.prefs !== null) {
      this.prefs.saveRecentSearches(next);
    }
  }

  /** 清空全部最近搜索记录。 */
  clearRecentSearches(): void {
    if (this.recentSearches.length === 0) {
      return;
    }
    this.recentSearches = [];
    if (this.prefs !== null) {
      this.prefs.saveRecentSearches([]);
    }
  }

  /** 把当前偏好写回磁盘。失败静默：下次启动回到默认值，不影响本会话。 */
  private persistPrefs(): void {
    if (this.prefs === null) {
      return;
    }
    this.prefs.save(this.displayCount, this.sortOrder, this.frecencyEnabled);
  }

  /** 从目录页返回时重新读勾选结果，只有扫描参数真正变化才会重扫。 */
  async refreshSelection(): Promise<void> {
    if (this.rootManager === null || this.destroyed) {
      return;
    }
    await this.rootManager.reloadSelection();
    if (this.destroyed || this.rootManager === null) {
      return;
    }
    this.syncSelection();
    if (!this.authorized) {
      return;
    }
    this.applyScanConfig(false);
  }

  /** 注册引擎状态观察器；传回的是原生快照本身，调用方只读不缓存。 */
  onStatus(listener: (status: EngineStatus) => void): void {
    if (!this.destroyed && this.statusListeners.indexOf(listener) < 0) {
      this.statusListeners.push(listener);
    }
  }

  offStatus(listener: (status: EngineStatus) => void): void {
    const idx: number = this.statusListeners.indexOf(listener);
    if (idx >= 0) {
      this.statusListeners.splice(idx, 1);
    }
  }

  destroy(): void {
    this.destroyed = true;
    this.statusListeners = [];
    if (this.progressTimer >= 0) {
      clearInterval(this.progressTimer);
      this.progressTimer = -1;
    }
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    if (this.pendingBgRefreshTimer >= 0) {
      clearTimeout(this.pendingBgRefreshTimer);
      this.pendingBgRefreshTimer = -1;
    }
    if (this.rootWatcher !== null) {
      this.rootWatcher.stopAll();
      this.rootWatcher = null;
    }
  }

  onQueryChanged(value: string): void {
    const extracted = extractCompletedTokens(value, this.isComposingIme);
    if (extracted.tokens.length > 0) {
      let next: QueryToken[] = this.queryTokens.slice();
      for (const tok of extracted.tokens) {
        if (tok.facet === 'ext' || tok.facet === 'type') {
          if (!next.some((t) => t.id === tok.id)) {
            next.push(tok);
          }
        } else {
          next = upsertFacetToken(next, tok, tok.facet);
        }
      }
      this.queryTokens = next;
      this.query = extracted.rest;
    } else {
      if (value === this.query) {
        return;
      }
      this.query = value;
    }
    this.scheduleSearch();
  }

  setComposingIme(composing: boolean): void {
    this.isComposingIme = composing;
  }

  removeQueryToken(id: string): void {
    const next: QueryToken[] = this.queryTokens.filter((t) => t.id !== id);
    if (next.length === this.queryTokens.length) {
      return;
    }
    this.queryTokens = next;
    this.doSearch(true);
  }

  popLastQueryToken(): boolean {
    if (this.queryTokens.length === 0) {
      return false;
    }
    this.queryTokens = this.queryTokens.slice(0, this.queryTokens.length - 1);
    this.doSearch(true);
    return true;
  }

  clearQueryTokens(): void {
    if (this.queryTokens.length === 0) {
      return;
    }
    this.queryTokens = [];
    this.doSearch(true);
  }

  setSizeToken(rawSize: string | null): void {
    const tok: QueryToken | null = rawSize !== null ? parseSingleToken(`size:${rawSize}`) : null;
    this.queryTokens = upsertFacetToken(this.queryTokens, tok, 'size');
    this.doSearch(true);
  }

  setDmToken(rawDm: string | null): void {
    const tok: QueryToken | null = rawDm !== null ? parseSingleToken(`dm:${rawDm}`) : null;
    this.queryTokens = upsertFacetToken(this.queryTokens, tok, 'dm');
    this.doSearch(true);
  }

  activeSizeRaw(): string {
    const found = this.queryTokens.find((t) => t.facet === 'size');
    return found !== undefined ? found.raw.slice('size:'.length) : '';
  }

  activeDmRaw(): string {
    const found = this.queryTokens.find((t) => t.facet === 'dm');
    return found !== undefined ? found.raw.slice('dm:'.length) : '';
  }

  fullComposedQuery(): string {
    const base: string = composeFullQuery(this.queryTokens, this.query);
    if (this.activeRootPath.length === 0) {
      return base;
    }
    const prefix: string = `in:"${this.activeRootPath}"`;
    return base.length > 0 ? `${prefix} ${base}` : prefix;
  }

  /** 左侧「索引目录」点击：筛选当前目录文件；再次点击同一目录则取消筛选、回到全部目录。 */
  toggleRootFilter(rootPath: string): void {
    this.activeRootPath = this.activeRootPath === rootPath ? '' : rootPath;
    this.doSearch(true);
  }

  /** 清除当前目录范围筛选，回到全部已索引目录。 */
  clearRootFilter(): void {
    if (this.activeRootPath.length === 0) {
      return;
    }
    this.activeRootPath = '';
    this.doSearch(true);
  }

  /** 是否存在除普通关键词之外的附加筛选条件（分类 / 目录 / 后缀 / 条件胶囊）。 */
  hasNonQueryFilters(): boolean {
    return this.activeMask !== KIND_ALL
      || this.activeRootPath.length > 0
      || this.extFilter.length > 0
      || this.queryTokens.length > 0;
  }

  /** 汇总当前生效的附加筛选文案，供无结果空态清晰提示。 */
  activeFilterLabels(): string[] {
    const labels: string[] = [];
    if (this.activeMask !== KIND_ALL) {
      const maskLabel = this.kindMaskLabel(this.activeMask);
      if (maskLabel.length > 0) {
        labels.push(maskLabel);
      }
    }
    if (this.activeRootPath.length > 0) {
      labels.push(scanRootLabel(this.activeRootPath));
    }
    if (this.extFilter.length > 0) {
      labels.push(this.extFilter.map((e: string): string => `.${e}`).join(' / '));
    }
    for (const tok of this.queryTokens) {
      labels.push(tok.label);
    }
    return labels;
  }

  private kindMaskLabel(mask: number): string {
    switch (mask) {
      case KIND_DOCUMENT:
        return '文档';
      case KIND_IMAGE:
        return '图片';
      case KIND_VIDEO:
        return '视频';
      case KIND_AUDIO:
        return '音频';
      case KIND_ARCHIVE:
        return '压缩包';
      case KIND_CODE:
        return '代码';
      case KIND_FOLDER:
        return '文件夹';
      case KIND_OTHER:
        return '其他';
      default:
        return '';
    }
  }

  /** 一键清空分类、目录、后缀与条件胶囊，保留搜索框关键词并立即在全部文件中重搜。 */
  clearAllFiltersKeepQuery(): void {
    if (!this.hasNonQueryFilters()) {
      return;
    }
    this.activeMask = KIND_ALL;
    this.activeRootPath = '';
    this.extFilter = [];
    this.queryTokens = [];
    this.doSearch(true);
  }

  toggleSimilarSection(): void {
    const next: SimilarSectionState = SimilarListModel.nextStateOnToggle(this.similarState);
    if (next === this.similarState) {
      return;
    }
    this.similarState = next;
    if (next === 'expanded') {
      this.fetchSimilarHits(false);
    } else if (next === 'collapsed') {
      this.similarSeq++;
      this.similarHits = [];
    }
  }

  private fetchSimilarHits(autoFallback: boolean): void {
    if (!this.engineStarted || this.selectedCount === 0) {
      this.similarHits = [];
      if (autoFallback) {
        this.similarState = 'hidden';
      }
      return;
    }
    const simSeq: number = ++this.similarSeq;
    const fullQuery: string = this.fullComposedQuery();
    const exts: string[] = this.extFilter.length > 0 ? this.extFilter.slice() : [];
    const maskSnapshot: number = this.activeMask;
    const sortSnapshot: SortOrder = this.sortOrder;

    SearchRepository.searchAsync(
      fullQuery,
      maskSnapshot,
      50,
      sortSnapshot,
      exts,
      SEARCH_MODE_SIMILAR_ONLY,
      0
    ).then((simResult) => {
      if (this.destroyed || simSeq !== this.similarSeq) {
        return;
      }
      const items: ResultItem[] = simResult.hits.map(
        (h: SearchHit): ResultItem => new ResultItem(h, false)
      );
      this.similarHits = items;
      if (autoFallback) {
        this.similarState = items.length > 0 ? 'auto_fallback' : 'hidden';
      }
      if (items.length > 0) {
        this.hydrateItems(items.slice(0, HYDRATE_MAX));
      }
    });
  }

  refreshWatchedRoots(): void {
    if (this.destroyed || !this.engineStarted || this.rootWatcher === null) {
      return;
    }
    this.rootWatcher.refreshAllNow();
  }

  /** 立即冲刷待执行的防抖搜索（如用户快速打字后立刻按 Enter 打开首条结果）。 */
  flushPendingSearch(): void {
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
      this.doSearch(true);
    }
  }

  /**
   * 切换左侧智能分类：
   * - 再次点击当前已选中分类时保持在当前分类（若已有后缀过滤则复位清空后缀，否则无操作）；
   * - 切换到新分类时一律清空上一个分类的已选后缀，避免残留不可见的幽灵过滤。
   */
  onFilterChanged(mask: number): void {
    if (this.activeMask === mask) {
      if (this.extFilter.length === 0) {
        return;
      }
      this.extFilter = [];
      this.doSearch(true);
      return;
    }
    this.activeMask = mask;
    if (this.extFilter.length > 0) {
      this.extFilter = [];
    }
    if (this.queryTokens.some((t) => t.facet === 'type' || t.facet === 'ext')) {
      this.queryTokens = this.queryTokens.filter((t) => t.facet !== 'type' && t.facet !== 'ext');
    }
    this.doSearch(true);
  }

  /** 切换单个后缀胶囊的选中状态（支持多选 OR）。 */
  toggleExt(ext: string): void {
    const cur: string[] = this.extFilter.slice();
    const idx: number = cur.indexOf(ext);
    const added: boolean = idx < 0;
    if (idx >= 0) {
      cur.splice(idx, 1);
    } else {
      cur.push(ext);
    }
    this.extFilter = cur;
    if (added && !extsMatchMask([ext], this.activeMask)) {
      this.activeMask = KIND_ALL;
    }
    this.doSearch(true);
  }

  /** 清空全部后缀过滤。 */
  clearExts(): void {
    if (this.extFilter.length === 0) {
      return;
    }
    this.extFilter = [];
    this.doSearch(true);
  }

  /** 添加用户自定义后缀（支持空格/逗号多词）并立即激活过滤。 */
  addCustomExt(raw: string): void {
    const parsed: string[] = normalizeExtInput(raw);
    if (parsed.length === 0) {
      return;
    }
    const nextCustom: string[] = this.customExts.slice();
    const nextActive: string[] = this.extFilter.slice();
    let needsAllKind: boolean = false;
    for (const ext of parsed) {
      if (!nextCustom.includes(ext)) {
        nextCustom.push(ext);
      }
      if (!nextActive.includes(ext)) {
        nextActive.push(ext);
      }
      if (!extsMatchMask([ext], this.activeMask)) {
        needsAllKind = true;
      }
    }
    this.customExts = nextCustom;
    this.extFilter = nextActive;
    if (needsAllKind) {
      this.activeMask = KIND_ALL;
    }
    hilog.info(LOG_DOMAIN, LOG_TAG, `custom ext added: [${parsed.join(',')}]`);
    this.doSearch(true);
  }

  /** 移除用户自定义后缀胶囊。 */
  removeCustomExt(ext: string): void {
    this.customExts = this.customExts.filter((e: string): boolean => e !== ext);
    if (this.extFilter.includes(ext)) {
      this.extFilter = this.extFilter.filter((e: string): boolean => e !== ext);
      this.doSearch(true);
    }
  }

  /** 选中某一行（支持 Ctrl 切换多选与 Shift 区间多选）并联动右侧详情栏。 */
  selectItem(item: ResultItem, ctrl: boolean = false, shift: boolean = false): void {
    this.similarFocused = false;
    const currentState: MultiSelectState = {
      paths: this.selectedPaths,
      anchorPath: this.multiSelectAnchor,
    };
    let nextState: MultiSelectState;
    if (shift) {
      const hitPaths: string[] = this.hits.map((h: ResultItem): string => h.path);
      if (hitPaths.indexOf(item.path) >= 0) {
        nextState = selectMultiRange(currentState, hitPaths, item.path);
      } else {
        const simPaths: string[] = this.similarHits.map((s: ResultItem): string => s.path);
        if (simPaths.indexOf(item.path) >= 0) {
          nextState = selectMultiRange(currentState, simPaths, item.path);
        } else {
          nextState = selectSinglePath(item.path);
        }
      }
    } else if (ctrl) {
      nextState = toggleMultiSelectPath(currentState, item.path);
    } else {
      nextState = selectSinglePath(item.path);
    }
    this.selectedPaths = nextState.paths;
    this.multiSelectAnchor = nextState.anchorPath;
    if (nextState.paths.indexOf(item.path) >= 0) {
      this.selectedPath = item.path;
      this.selectedItem = item;
    } else if (nextState.paths.length > 0) {
      const lastPath: string = nextState.paths[nextState.paths.length - 1];
      this.selectedPath = lastPath;
      this.selectedItem = this.findItemByPath(lastPath);
    }
    // 跨屏 Shift 多选可能包含尚未水合的行，补一次水合确保汇总总大小准确。
    if (nextState.paths.length > 1) {
      const selected: ResultItem[] = this.selectedItems;
      for (let i = 0; i < selected.length; i += HYDRATE_MAX) {
        this.hydrateItems(selected.slice(i, i + HYDRATE_MAX));
      }
    }
  }

  isPathSelected(path: string): boolean {
    if (this.selectedPaths.length > 0) {
      return this.selectedPaths.indexOf(path) >= 0;
    }
    return path.length > 0 && path === this.selectedPath;
  }

  /** V2 计算属性：缓存当前选中项数组，避免父组件无关刷新时重复分配数组触发 PreviewPane 重绘。 */
  @Computed
  get selectedItems(): ResultItem[] {
    if (this.selectedPaths.length === 0) {
      return this.selectedItem !== null ? [this.selectedItem] : [];
    }
    const items: ResultItem[] = [];
    for (const p of this.selectedPaths) {
      const found: ResultItem | null = this.findItemByPath(p);
      if (found !== null) {
        items.push(found);
      }
    }
    if (items.length === 0 && this.selectedItem !== null) {
      return [this.selectedItem];
    }
    return items;
  }

  getSelectedItems(): ResultItem[] {
    return this.selectedItems;
  }

  clearMultiSelect(): void {
    if (this.selectedPaths.length <= 1) {
      return;
    }
    const keep: string = this.selectedPath.length > 0 ? this.selectedPath : this.selectedPaths[0];
    this.selectedPaths = keep.length > 0 ? [keep] : [];
    this.multiSelectAnchor = keep;
    this.selectedPath = keep;
    this.selectedItem = keep.length > 0 ? this.findItemByPath(keep) : null;
  }

  private findItemByPath(path: string): ResultItem | null {
    const inHits = this.hits.find((it: ResultItem): boolean => it.path === path);
    if (inHits !== undefined) {
      return inHits;
    }
    const inSim = this.similarHits.find((it: ResultItem): boolean => it.path === path);
    return inSim !== undefined ? inSim : null;
  }

  private syncMultiSelectWithList(): void {
    const visiblePaths: string[] = [];
    for (const h of this.hits) {
      visiblePaths.push(h.path);
    }
    for (const s of this.similarHits) {
      visiblePaths.push(s.path);
    }
    const reconciled: MultiSelectState = reconcileMultiSelect(
      { paths: this.selectedPaths, anchorPath: this.multiSelectAnchor },
      visiblePaths,
      this.selectedPath
    );
    this.selectedPaths = reconciled.paths;
    this.multiSelectAnchor = reconciled.anchorPath;
    // 强制保持不变量：主选中项必须落在已存活的 selectedPaths 内，避免高亮行与详情栏脱节。
    if (reconciled.paths.length === 0) {
      this.selectedPath = '';
      this.selectedItem = null;
    } else if (reconciled.paths.indexOf(this.selectedPath) < 0) {
      const primary: string = reconciled.paths[reconciled.paths.length - 1];
      this.selectedPath = primary;
      this.selectedItem = this.findItemByPath(primary);
    }
  }

  /**
   * 文件或目录移入回收站后：
   * - O(1) 通知 Rust Overlay 隐藏该路径（含目录子树前缀），不触发全量重搜；
   * - 仅原地摘除当前可见列表中的对应条目，性能开销最小化。
   */
  removeDeletedItem(path: string, isDir: boolean): void {
    SearchRepository.removeIndexedPath(path, isDir);
    const clean: string = path.length > 1 ? path.replace(/\/+$/, '') : path;
    const prefix: string = `${clean}/`;
    const matchesDeleted = (p: string): boolean => p === clean || (isDir && p.startsWith(prefix));

    const prevCount: number = this.hits.length;
    const prevIndex: number = this.hits.findIndex((it: ResultItem): boolean => matchesDeleted(it.path));
    const nextHits: ResultItem[] = this.hits.filter((it: ResultItem): boolean => !matchesDeleted(it.path));
    const removedCount: number = prevCount - nextHits.length;
    this.lastRawHits = this.lastRawHits.filter((h: SearchHit): boolean => !matchesDeleted(h.path));
    this.similarHits = this.similarHits.filter((it: ResultItem): boolean => !matchesDeleted(it.path));
    this.hits = nextHits;
    this.resultCount = nextHits.length;
    if (this.totalMatched > 0) {
      this.totalMatched = Math.max(nextHits.length, this.totalMatched - removedCount);
    }
    if (this.indexedCount > 0) {
      this.indexedCount = Math.max(0, this.indexedCount - removedCount);
    }

    if (this.selectedPath.length > 0 && matchesDeleted(this.selectedPath)) {
      this.similarFocused = false;
      if (nextHits.length > 0) {
        const nextIdx: number = Math.min(Math.max(0, prevIndex), nextHits.length - 1);
        this.selectedPath = nextHits[nextIdx].path;
        this.selectedItem = nextHits[nextIdx];
      } else {
        this.selectedPath = '';
        this.selectedItem = null;
      }
    }
    this.syncMultiSelectWithList();
  }

  /**
   * 键盘上下方向键移动选中行（步长 delta = -1 / +1），返回新选中下标；无结果返回 -1。
   * 供页面同步滚动列表使选中行保持在视口内。
   */
  moveSelection(delta: number): number {
    const len: number = this.hits.length;
    const simLen: number = this.similarHits.length;
    const mapping: SimilarMappingInput = { primaryCount: len, similarCount: simLen, state: this.similarState };
    const totalRows: number = SimilarListModel.totalRows(mapping);
    if (totalRows === 0) {
      return -1;
    }

    let curRow: number = -1;
    if (this.similarFocused) {
      curRow = len;
    } else {
      for (let i = 0; i < len; i++) {
        if (this.hits[i].path === this.selectedPath) {
          curRow = i;
          break;
        }
      }
      if (curRow < 0 && SimilarListModel.showsSimilarHits(this.similarState)) {
        for (let i = 0; i < simLen; i++) {
          if (this.similarHits[i].path === this.selectedPath) {
            curRow = len + 1 + i;
            break;
          }
        }
      }
    }

    let nextRow: number;
    if (curRow < 0) {
      nextRow = delta >= 0 ? 0 : totalRows - 1;
    } else {
      nextRow = Math.max(0, Math.min(totalRows - 1, curRow + delta));
    }

    const resolved: SimilarRowRef | null = SimilarListModel.resolveRow(nextRow, mapping);
    if (resolved === null) {
      return -1;
    }
    if (resolved.kind === 'header') {
      this.similarFocused = true;
      return nextRow;
    }
    this.similarFocused = false;
    const target: ResultItem = resolved.kind === 'primary'
      ? this.hits[resolved.index]
      : this.similarHits[resolved.index];
    this.selectedPath = target.path;
    this.selectedItem = target;
    this.selectedPaths = [target.path];
    this.multiSelectAnchor = target.path;
    return nextRow;
  }

  togglePreview(): void {
    this.showPreview = !this.showPreview;
  }

  /**
   * 改变列表呈现条数（20/50/100/200）。
   *
   * 只影响渲染规模，不影响查询：Rust 始终按 MAX_RESULTS 返回，
   * 这里只是把前 N 条放进 `hits`，所以不需要重新查询、瞬间生效。
   * 但要回顶——用户缩了列表长度，原滚动位置可能已经越界。
   */
  onDisplayCountChanged(count: number): void {
    this.userSetDisplayCount = true;
    if (count === this.displayCount) {
      return;
    }
    this.displayCount = count;
    if (this.engineStarted && this.selectedCount > 0) {
      if (this.searchTimer >= 0) {
        clearTimeout(this.searchTimer);
        this.searchTimer = -1;
        this.doSearch(true);
      } else if (this.lastRawHits.length > 0) {
        const visible: SearchHit[] = this.lastRawHits.slice(0, this.displayCount);
        this.applyHits(visible);
        this.scrollResetToken++;
      } else {
        this.doSearch(true);
      }
    }
    this.persistPrefs();
  }

  /** 拉起系统 Picker 授权目录；返回是否已获得授权（不提前开扫，等目录页保存后再扫）。 */
  async authorizeRoot(): Promise<boolean> {
    if (this.rootManager === null) {
      return false;
    }
    if (this.authInFlight !== null) {
      return this.authInFlight;
    }
    const run = async (): Promise<boolean> => {
      if (this.rootManager === null) {
        return false;
      }
      const ok: boolean = await this.rootManager.authorize();
      if (this.destroyed || this.rootManager === null) {
        return false;
      }
      if (ok) {
        await this.rootManager.reloadSelection();
        if (this.destroyed) {
          return false;
        }
      }
      this.syncSelection();
      return ok;
    };
    const pending: Promise<boolean> = run().finally(() => {
      this.authInFlight = null;
    });
    this.authInFlight = pending;
    return pending;
  }

  /**
   * 进入目录选择页前的守卫：已授权直接放行，未授权先拉起 Picker。
   *
   * 目录页依赖授权根，未授权进去只会看到空白，所以跳转前先在这里挡住。
   */
  async ensureAuthorized(): Promise<boolean> {
    if (this.authorized) {
      return true;
    }
    return this.authorizeRoot();
  }

  /**
   * 用户主动「重新扫描」：不做配置比对，强制重新遍历。
   *
   * 这里必须自己兜住连点：新扫描会递增 generation 让旧线程立刻退出，
   * 连点等于把一次完整遍历拆成两段、白烧一次 I/O。所以扫描中、或距上次
   * 点击不足一个最小间隔，直接忽略——标题栏按钮此时已置灰，忽略不会让用户觉得失灵。
   *
   * **校准期间可以重扫**：名字阶段只有 1.5~6.4 秒，校准要 18~38 秒，
   * 把按钮在这 30 多秒里锁死没有道理（这正是拆分两个阶段的目的）。
   * 换代会让旧校准线程在下一个批次边界自行退出（`ScanJob::is_stale`），
   * 它的写入与收尾都会被索引层的代际门禁拒绝。
   */
  /** 接收来自全局快速搜索窗的无损交接：同步关键词、胶囊与类型筛选并立即重查。 */
  applyHandoff(payload: HandoffPayload): void {
    this.query = payload.rawQuery;
    this.queryTokens = payload.tokens.slice();
    this.activeMask = payload.typeMask;
    this.doSearch(true);
  }

  rescan(): boolean {
    const now: number = Date.now();
    if (!this.authorized || this.selectedCount === 0 || this.scanning || now - this.lastRescanAt < RESCAN_MIN_INTERVAL_MS) {
      hilog.info(LOG_DOMAIN, LOG_TAG, 'rescan ignored: unauthorized, empty scope, scanning or throttled');
      return false;
    }
    const started: boolean = this.applyScanConfig(true);
    if (started) {
      this.lastRescanAt = now;
    }
    return started;
  }

  /**
   * 唯一的扫描入口：冷启动、目录页返回、重新授权三条路径都收敛到这里。
   * 返回 true 表示确实启动了一轮新的扫描。
   *
   * 配置与上次生效值相同就直接返回。用户只进目录页看一眼又退出来时，
   * 重扫是纯浪费：虽然增量扫描不再清空索引、列表不会闪，但整棵树仍要
   * 重新遍历一遍，没必要为「什么都没改」付这个 I/O。
   */
  private applyScanConfig(force: boolean): boolean {
    if (this.rootManager === null) {
      return false;
    }
    const next: ScanConfig = this.rootManager.getScanConfig();
    // 未启动引擎且没有范围：保持现状，等用户勾选目录后再拉起。
    if (next.isEmpty() && !this.engineStarted) {
      this.clearResults();
      return false;
    }
    const applied: ScanConfig | null = this.appliedConfig;
    if (!force && applied !== null && applied.equals(next)) {
      hilog.info(LOG_DOMAIN, LOG_TAG, `scan config unchanged (${next.describe()}), skip rescan`);
      return false;
    }
    try {
      if (next.isEmpty()) {
        if (this.rootWatcher !== null) {
          this.rootWatcher.stopAll();
        }
        // 已启动引擎后把全部目录取消勾选：同步空配置并立即清空界面结果与扫描态，
        // 避免界面残留旧目录文件导致「尚未选择搜索范围」空态不可达。
        SearchRepository.updateRoots([], next.excludeNames, next.excludePaths);
        this.appliedConfig = next;
        this.clearResults();
        this.scanning = false;
        this.calibrating = false;
        this.metaDone = 0;
        this.metaTotal = 0;
        this.stopProgressPolling();
        hilog.info(LOG_DOMAIN, LOG_TAG, 'scan config cleared (0 roots)');
        return false;
      }
      if (this.engineStarted) {
        SearchRepository.updateRoots(next.roots, next.excludeNames, next.excludePaths, force);
        this.startProgressPolling();
      } else {
        // cacheDir 只在首次 init 时给：快照就知道该写哪儿了。
        // 用沙箱 cacheDir 而不是 hmdfs 路径 —— 后者单次 I/O 走 FUSE，慢两个数量级。
        SearchRepository.init(
          next.roots,
          next.excludeNames,
          next.excludePaths,
          this.cacheDir,
          this.filesDir,
          force
        );
        SearchRepository.setFrecencyEnabled(this.frecencyEnabled);
        this.engineStarted = true;
        this.startProgressPolling();
        // 启动即查一次，边扫边出结果。
        this.doSearch();
      }
      // 只在提交成功后记录；失败时不更新，下次同配置还会重试。
      this.appliedConfig = next;
      if (this.rootWatcher !== null) {
        this.rootWatcher.syncRoots(sortScanRoots(next.roots, this.authorizedPath));
      }
      this.markScanStart();
      // 乐观置位：不等 NAPI 回调。点了「重新扫描」要立刻看到按钮置灰 + 转圈，
      // 否则会有几百毫秒的「点了没反应」。真实状态由轮询/回调纠正。
      this.scanning = true;
      // 同步清掉上一代的校准显示：`begin_generation` 在 Rust 侧已经把它复位了，
      // 这里不跟上的话会有一次轮询（500ms）显示「索引中 · 校准 37%」这种自相矛盾的状态。
      this.calibrating = false;
      this.metaDone = 0;
      this.metaTotal = 0;
      hilog.info(LOG_DOMAIN, LOG_TAG, `scan config applied (${next.describe()})`);
      return true;
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `apply scan config failed: ${e.code}`);
      return false;
    }
  }

  private clearResults(): void {
    this.similarSeq++;
    this.lastRawHits = [];
    this.hits = [];
    this.resultCount = 0;
    this.totalMatched = 0;
    this.selectedItem = null;
    this.selectedPath = '';
    this.selectedPaths = emptyMultiSelect().paths;
    this.multiSelectAnchor = '';
    this.searchCostMs = 0;
    this.similarState = 'hidden';
    this.similarHits = [];
    this.similarFocused = false;
    this.queryCalibratingHint = false;
  }

  private syncSelection(): void {
    if (this.rootManager === null) {
      return;
    }
    this.authorized = this.rootManager.isAuthorized();
    this.authorizedPath = this.rootManager.getAuthorizedPath();
    this.selectedCount = this.rootManager.getSelectedCount();
    this.scanRoots = sortScanRoots(this.rootManager.getScanRoots(), this.authorizedPath);
    if (this.activeRootPath.length > 0 && !this.scanRoots.includes(this.activeRootPath)) {
      this.activeRootPath = '';
    }
    if (!this.authorized || this.selectedCount === 0) {
      this.clearResults();
    }
  }

  private startProgressPolling(): void {
    if (this.progressTimer >= 0) {
      return;
    }
    this.progressTimer = setInterval(() => {
      if (this.destroyed) {
        return;
      }
      const status = SearchRepository.status();
      this.observeStatus(status);
    }, PROGRESS_POLL_MS) as number;
  }

  private stopProgressPolling(): void {
    if (this.progressTimer >= 0) {
      clearInterval(this.progressTimer);
      this.progressTimer = -1;
    }
  }

  /**
   * 搜索并刷新列表。
   *
   * `userInitiated` 只控制一件事：要不要把列表滚回顶部。
   * 用户主动改条件（输入、改筛选、改排序）→ 回顶；
   * 引擎推进（扫描增量、校准完成）→ 保持在原位。
   */
  private doSearch(userInitiated: boolean = false): void {
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    if (userInitiated && this.pendingBgRefreshTimer >= 0) {
      clearTimeout(this.pendingBgRefreshTimer);
      this.pendingBgRefreshTimer = -1;
    }
    if (!this.engineStarted) {
      return;
    }
    if (this.selectedCount === 0) {
      this.clearResults();
      return;
    }
    // 首屏错峰入场动画播放期间（460ms），后台增量扫描/校准触发的非用户刷新短暂延后合并，
    // 防止新修改的文件中途顶入顶部打断正在依次淡入的首屏波浪动效。
    if (!userInitiated && this.hits.length > 0 && this.animBatchAt > 0) {
      const elapsed: number = Date.now() - this.animBatchAt;
      const guardMs: number = 460;
      if (elapsed < guardMs) {
        if (this.pendingBgRefreshTimer < 0) {
          this.pendingBgRefreshTimer = setTimeout(() => {
            this.pendingBgRefreshTimer = -1;
            if (!this.destroyed) {
              this.doSearch(false);
            }
          }, guardMs - elapsed + 20) as number;
        }
        return;
      }
    }
    const startedAt: number = Date.now();
    const seq: number = this.searchGate.nextSeq();
    const exts: string[] = this.extFilter.length > 0 ? this.extFilter.slice() : [];
    const fullQuery: string = this.fullComposedQuery();
    const querySnapshot: string = this.query;
    const maskSnapshot: number = this.activeMask;
    const sortSnapshot: SortOrder = this.sortOrder;

    // Stale-while-revalidate：异步查询期间保留现有 hits 不清空，避免列表闪烁。
    SearchRepository.searchAsync(
      fullQuery,
      maskSnapshot,
      MAX_RESULTS,
      sortSnapshot,
      exts,
      SEARCH_MODE_PRIMARY,
      seq
    ).then((result) => {
      if (this.destroyed || !this.searchGate.shouldApply(result.seq ?? seq, Boolean(result.cancelled))) {
        return;
      }
      this.searchCostMs = Math.max(0, Date.now() - startedAt);
      this.totalMatched = result.totalMatched;
      const hasMetaFilter: boolean = this.activeSizeRaw().length > 0
        || this.activeDmRaw().length > 0
        || fullQuery.toLowerCase().includes('size:')
        || fullQuery.toLowerCase().includes('dm:');
      this.queryCalibratingHint = Boolean(result.calibrating) && hasMetaFilter;
      this.lastRawHits = result.hits;
      const wasEmpty: boolean = this.hits.length === 0;
      const visible: SearchHit[] = result.hits.slice(0, this.displayCount);
      const now: number = Date.now();
      if (visible.length > 0 && (wasEmpty || (userInitiated && now - this.animBatchAt >= 260))) {
        this.animBatchAt = now;
        this.animBatch++;
      }
      this.applyHits(visible);

      const strictLiteral: boolean = hasStrictLiteralToken(querySnapshot);
      const hasPlainTerm: boolean = hasPlainNameTerm(querySnapshot);
      if (hasPlainTerm && SimilarListModel.canOfferSimilar(querySnapshot, strictLiteral)) {
        if (result.totalMatched === 0) {
          this.fetchSimilarHits(true);
        } else if (userInitiated) {
          this.similarSeq++;
          this.similarState = 'collapsed';
          this.similarHits = [];
        } else if (this.similarState === 'expanded') {
          this.fetchSimilarHits(false);
        } else {
          this.similarState = 'collapsed';
        }
      } else {
        this.similarSeq++;
        this.similarState = 'hidden';
        this.similarHits = [];
      }
      if (userInitiated) {
        this.similarFocused = false;
        this.scrollResetToken++;
      }
    });
  }

  /**
   * 切换排序。
   *
   * 两种语义要分开：
   * - 点**同一个字段** → 翻转方向（用户想看反过来）；
   * - 点**另一个字段** → 用该字段的自然默认方向。
   *
   * 自然默认：名称升序（A→Z）、大小与时间降序（大的/新的在前）。
   * 按大小默认升序会把一堆 0 字节文件顶在最前，用户第一眼看到的就是垃圾。
   */
  onSortChanged(field: number): void {
    this.userSetSortOrder = true;
    if (field === SORT_RELEVANCE) {
      this.sortOrder = SortOrder.of(SORT_RELEVANCE, false);
    } else if (this.sortOrder.field === field) {
      this.sortOrder = SortOrder.of(field, !this.sortOrder.asc);
    } else {
      // 名称 A→Z 符合直觉；大小与时间「大的、新的在前」才是用户要的。
      const asc: boolean = field === SORT_NAME;
      this.sortOrder = SortOrder.of(field, asc);
    }
    this.doSearch(true);
    this.persistPrefs();
  }

  toggleFrecencyEnabled(): void {
    this.frecencyEnabled = !this.frecencyEnabled;
    SearchRepository.setFrecencyEnabled(this.frecencyEnabled);
    this.persistPrefs();
    if (this.sortOrder.field === SORT_RELEVANCE && this.query.trim().length > 0) {
      this.doSearch(false);
    }
  }

  clearFrecencyHistory(): void {
    SearchRepository.clearFrecency();
    if (this.sortOrder.field === SORT_RELEVANCE && this.query.trim().length > 0) {
      this.doSearch(false);
    }
  }

  /**
   * 视口水合：把屏幕上可见（含上下缓冲）但尚未确认的条目补齐 size/mtime。
   *
   * 只更新值，不重排、不回顶 —— 用户滚动时不希望列表自己在动。
   * 由 ResultList 在 onScrollIndex 里调用。
   */
  hydrateVisible(start: number, end: number): void {
    if (this.hits.length === 0) {
      return;
    }
    const from: number = Math.max(0, start - HYDRATE_BUFFER);
    const to: number = Math.min(this.hits.length - 1, end + HYDRATE_BUFFER);
    const slice: ResultItem[] = [];
    for (let i = from; i <= to && slice.length < HYDRATE_MAX; i++) {
      slice.push(this.hits[i]);
    }
    this.hydrateItems(slice);
  }

  private hydrateItems(targets: ResultItem[]): void {
    const paths: string[] = [];
    for (const item of targets) {
      // 已确认的不用再问：省掉一次跨语言往返。
      if (!item.verified && paths.length < HYDRATE_MAX) {
        paths.push(item.path);
      }
    }
    if (paths.length === 0) {
      return;
    }
    const metas = SearchRepository.hydratePaths(paths);
    if (metas.length === 0) {
      return;
    }
    // 按 path 写回：列表可能在请求与写回之间重排或换过 query，按下标必错。
    const byPath: Map<string, FileMeta> = new Map<string, FileMeta>();
    for (const m of metas) {
      byPath.set(m.path, m);
    }
    let touched: number = 0;
    for (const item of targets) {
      const m: FileMeta | undefined = byPath.get(item.path);
      // 失败条目也要写回：否则它保留旧值（若旧值是 0 就显示「0 B」）。
      // updateMeta 会按 failed 渲染成占位符。
      if (m !== undefined && (m.verified || m.failed)) {
        item.updateMeta(m);
        touched++;
      }
    }
    if (touched > 0) {
      hilog.info(LOG_DOMAIN, LOG_TAG, `hydrated ${touched}/${paths.length} visible rows`);
    }
  }

  /**
   * 把一次搜索结果合并进列表状态，同一个 path 复用同一个 ResultItem。
   *
   * 复用的意义不只是省对象：ranges 是 @Trace 字段，复用对象、只改字段，
   * 才能让 Repeat 判定「item 没变、不重建节点」的同时，靠 V2 属性订阅刷新高亮。
   * 每次新建对象则会退化成「所有可见行都算变化」，白走一遍节点更新。
   */
  private applyHits(hits: SearchHit[]): void {
    const prevPaths: string[] = this.hits.map((item: ResultItem): string => item.path);
    const nextPaths: string[] = hits.map((hit: SearchHit): string => hit.path);
    const plan: number[] = planMerge(prevPaths, nextPaths);

    const next: ResultItem[] = [];
    let created: number = 0;
    let reused: number = 0;
    let dropped: number = 0;
    for (let i = 0; i < hits.length; i++) {
      const at: number = plan[i];
      if (at === MERGE_DROP) {
        dropped++;
        continue;
      }
      if (at === MERGE_NEW) {
        created++;
        next.push(new ResultItem(hits[i], false));
      } else {
        // 复用旧对象：只有真的变了的内容才会写 @Trace 字段（update 内部先比较）。
        reused++;
        const item: ResultItem = this.hits[at];
        item.update(hits[i]);
        next.push(item);
      }
    }

    // 分割线单独一趟：丢弃重复项之后长度才最终确定，
    // 而且 Repeat 不会因为末尾增删重建前面的行，标志必须写进对象本身。
    for (let i = 0; i < next.length; i++) {
      next[i].showDivider = i < next.length - 1;
    }

    this.hits = next;
    this.resultCount = next.length;
    // 同步右侧预览选中项：优先保持当前路径，不在结果里则自动落在第一条。
    if (next.length === 0) {
      this.selectedItem = null;
      this.selectedPath = '';
      this.selectedPaths = [];
      this.multiSelectAnchor = '';
    } else {
      const kept: ResultItem | undefined = next.find((it: ResultItem): boolean => it.path === this.selectedPath);
      if (kept !== undefined) {
        this.selectedItem = kept;
      } else {
        this.selectedItem = next[0];
        this.selectedPath = next[0].path;
      }
      this.syncMultiSelectWithList();
    }
    // 复用率是这条通路的验收指标：扫描期轮询应当全部 reuse、created=0。
    hilog.debug(LOG_DOMAIN, LOG_TAG,
      `results new=${created} reuse=${reused} drop=${dropped} = ${next.length}`);
  }

  /** 提交扫描参数后开始计时；下一次 observeStatus 看到扫描结束就结算。 */
  private markScanStart(): void {
    this.scanStartedAt = Date.now();
    this.scanCostRecorded = false;
    this.calibrationStartedAt = 0;
  }

  /**
   * 扫描状态的唯一观察入口（轮询驱动）。
   *
   * 三件事在这里汇合：
   * 1. 名字变化：revision 或 count 变了就重查（否则新增/删除的文件不出现）；
   * 2. 命名空间结束：结算耗时、记下完成时刻（状态栏显示）；
   * 3. 元数据校准结束：再重查一次，让按大小/时间排序的结果用上真值。
   *
   * 刷新时**不传 userInitiated** —— 引擎推进不是用户操作，列表要保持原地。
   */
  private observeStatus(status: EngineStatus): void {
    // 原生层异常降级返回 EMPTY_STATUS（revision = -1），直接跳过，避免清零计数并破坏 lastRevision 基线。
    if (status.revision < 0) {
      return;
    }
    const scanning: boolean = status.scanning;
    const calibrating: boolean = status.calibrating;
    const count: number = status.count;
    const wasScanning: boolean = this.scanning;
    const wasCalibrating: boolean = this.calibrating;
    this.scanning = scanning;
    this.calibrating = calibrating;
    this.metaDone = status.metaDone;
    this.metaTotal = status.metaTotal;
    this.indexedCount = count;

    // 名字集合变了（新增/删除/改名）→ 必须重查，否则列表显示的是旧文件列表。
    // revision 是主判据（条目数不变也能发现改名），count 兜底。
    // 这里只用传入的这份快照，不再二次读取 —— 否则 count 与 revision
    // 来自不同时刻，会拼出自相矛盾的状态。
    const namesChanged: boolean =
      this.lastRevision >= 0 &&
      (status.revision !== this.lastRevision || count !== this.lastIndexedCount);
    this.lastRevision = status.revision;
    this.lastIndexedCount = count;

    if (scanning) {
      if (this.scanStartedAt === 0) {
        this.scanStartedAt = Date.now();
      }
      // 名字变了就刷新，但这是「引擎推进」不是用户操作 → 不回顶。
      if (namesChanged) {
        this.doSearch();
      }
      return;
    }

    // 命名空间结束：结算耗时，并记下完成时刻给状态栏用。
    //
    // 判定用 `wasScanning` 而不是「count > 0」：名字阶段结束才是「扫描用时」这个
    // 数字的语义终点。元数据校准还要再跑 18~38 秒，但那不是用户等待的时间。
    if (this.scanStartedAt > 0 && !this.scanCostRecorded && wasScanning) {
      this.scanCostMs = Math.max(1, Date.now() - this.scanStartedAt);
      this.scanCostRecorded = true;
      this.scanStartedAt = 0;
      this.lastScanAtMs = Date.now();
      if (calibrating) {
        this.calibrationStartedAt = Date.now();
      }
      hilog.info(LOG_DOMAIN, LOG_TAG,
        `phase1 namespace scan finished in ${this.scanCostMs}ms, files=${count}`);
      if (this.pendingOnboardingGuide && !this.onboardingGuideShown) {
        this.onboardingGuideTrigger += 1;
      }
    } else if (!wasCalibrating && calibrating && this.calibrationStartedAt === 0) {
      this.calibrationStartedAt = Date.now();
    }

    // 校准刚结束：结算校准耗时、播放轻柔完成提示音，并再查一次让按大小/时间排序换成本轮真值。
    const calibrationDone: boolean = wasCalibrating && !calibrating;
    if (calibrationDone) {
      this.calibrationCostMs = this.calibrationStartedAt > 0
        ? Math.max(1, Date.now() - this.calibrationStartedAt)
        : 0;
      this.calibrationStartedAt = 0;
      hilog.info(LOG_DOMAIN, LOG_TAG,
        `phase2 meta calibration finished in ${this.calibrationCostMs}ms (phase1=${this.scanCostMs}ms, verified=${status.metaDone}/${status.metaTotal})`);
    }

    if (wasScanning || namesChanged || calibrationDone) {
      // 关键：不传 userInitiated，列表保持在用户当前滚动位置，只是数据变新。
      this.doSearch();
    }
    // 转发给空间分布视图：校准进度的自动重算挂在列表已有的轮询上，零额外定时器。
    for (const listener of this.statusListeners) {
      listener(status);
    }
    // 扫描与元数据校准均结束后停止 500ms 轮询，避免空闲或后台期持续跨 NAPI 唤醒。
    if (!scanning && !calibrating) {
      this.stopProgressPolling();
    }
  }

  private scheduleSearch(): void {
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
    }
    this.searchTimer = setTimeout(() => {
      // 与 progressTimer 一样的复位约定：执行完就把 id 清掉，
      // 避免后续 clearTimeout 一个已失效的 id。
      this.searchTimer = -1;
      if (this.destroyed) {
        return;
      }
      this.doSearch(true);
    }, SEARCH_DEBOUNCE_MS) as number;
  }
}
