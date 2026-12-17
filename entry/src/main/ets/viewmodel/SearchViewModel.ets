import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { EngineStatus, FileMeta, SearchHit, SearchResult } from 'libfilesearch.so';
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
import { QuickLauncherCoordinator } from '../data/service/QuickLauncherCoordinator';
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
import { ScanRootManager } from '../data/service/ScanRootManager';
import {
  emptyMultiSelect,
  MultiSelectState,
  selectMultiRange,
  selectSinglePath,
  toggleMultiSelectPath
} from '../domain/MultiSelectModel';
import { pushRecentSearch, removeRecentSearch } from '../domain/RecentSearchHistory';
import { SimilarListModel, SimilarMappingInput, SimilarRowRef, SimilarSectionState } from '../domain/SimilarListModel';

/** 连续多少次状态读取异常/无效帧后判定状态机失败并停止轮询（500ms × 3 = 1.5s）。 */
const STATUS_FAILURE_THRESHOLD: number = 3;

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

  // ── P2-13 / P3-02 / P2-04 扫描与搜索错误可观察状态（UI 契约字段，名字不可改）────────────
  /** 扫描错误/部分失败摘要（'' 表示无错误）；正常扫描结束且无失败时清除。 */
  @Trace scanError: string = '';
  /** 最近一轮扫描的失败条目计数（部分失败时 > 0，反映在 UI 提示上）。 */
  @Trace failedCount: number = 0;
  /** 最近一轮扫描是否正常成功：清空/取消/失败均为 false，仅正常结束且无失败为 true。 */
  @Trace lastScanSucceeded: boolean = false;
  /** 800ms 重扫节流是否生效（响应式，供按钮禁用/提示）。 */
  @Trace rescanCooldownActive: boolean = false;
  /** 当前禁止重扫的原因：'' | 'scanning' | 'throttled' | 'empty' | 'unauthorized' | 'failed'。 */
  @Trace rescanBlockedReason: string = '';
  /** 最近一次主/相似搜索失败的用户可读提示；成功后清除。 */
  @Trace searchError: string = '';
  /** 每次搜索失败更新的时间戳，供 UI @Monitor 弹 toast。 */
  @Trace searchErrorAt: number = 0;
  /** 是否存在用户发起的待防抖/在途搜索：为 true 时旧 selectedItem 已失效，动作快捷键应忽略。 */
  @Trace searchPending: boolean = false;
  /** 当前授权实际模式：'rw' | 'ro'（未授权 / 激活异常时为空或 'ro'）。 */
  @Trace accessMode: string = '';
  /** 冷启动权限激活瞬时失败的用户可读提示（'' 表示无）；不因瞬时 IPC 错误丢弃持久化授权（P2-33）。 */
  @Trace activationNotice: string = '';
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

  // ── 内部状态机（非 UI 观察）────────────────────────────────────────────────────────────
  /** 最近一次「重新扫描」触发的 800ms 冷却定时器。 */
  private rescanCooldownTimer: number = -1;
  /** 连续状态读取失败计数（revision < 0 或 status() 异常兜底帧）。 */
  private statusFailureCount: number = 0;
  /** 后台刷新（扫描/水合/删除/页面恢复）待合并标记：不抢用户防抖/在途用户查询（P3-05）。 */
  private bgRefreshPending: boolean = false;
  /** 当前是否有主搜索请求在途。 */
  private searchInFlight: boolean = false;
  /** 在途主搜索是否为用户发起。 */
  private userSearchInFlight: boolean = false;
  /** 当前在途主搜索的 seq（旧请求晚到时不得清掉新请求的标记）。 */
  private activeSearchSeq: number = 0;
  /** 页面是否处于隐藏/后台（onPageHide → true；暂停轮询与 watcher）。 */
  private pageHidden: boolean = false;
  /** 非空范围/排除变更后，新 store 尚未提交：旧索引结果不得上屏（P2-01）。 */
  private configCommitPending: boolean = false;
  /** 配置变更窗口内被丢弃的用户查询：提交后以 userInitiated 语义重放（滚动回顶等）。 */
  private deferredUserSearch: boolean = false;
  /** 用户是否在冷启动异步读盘期间改过对应偏好/历史（P3-07：防止旧值覆盖新值）。 */
  private userSetFrecency: boolean = false;
  private userSetRecentSearches: boolean = false;
  /** 已经呈递过的激活失败提示来源值；来源清空后才允许同一文案再次提示（配合 UI 去重）。 */
  private lastMirroredActivationNotice: string = '';
  /** activationNotice 短暂展示后自动清空的定时器（UI @Monitor 依赖「非空 → 空」重置去重状态）。 */
  private activationNoticeClearTimer: number = -1;
  /** 是否有相似结果请求在途：后台主查询必须避让，禁止用新 seq 取消用户正在等待的相似加载（T9）。 */
  private similarInFlight: boolean = false;
  /** 相似请求被取消后的有界补拉次数；成功落定/新展开/新主结果时清零。 */
  private similarCancelledRetries: number = 0;
  /**
   * 在途/待防抖的用户查询被本地删除等操作作废、但尚未以用户语义重放（T14）：
   * 期间 `searchPending` 保持 true 且选中项保持为空，直到重放的用户查询落定。
   */
  private userQueryReplayPending: boolean = false;

  /** 冷启动初始化：恢复偏好、校验持久化授权并在已授权时启动引擎扫描。 */
  async initialize(context: common.UIAbilityContext): Promise<void> {
    // 快照固定放沙箱 cacheDir：它是「可重建数据」，系统空间紧张时允许清理，
    // 清掉也只是下次启动慢一点，语义正好对得上。
    this.cacheDir = context.cacheDir;
    this.filesDir = context.filesDir;
    this.rootWatcher = new RootWatcherService(() => {
      this.handleExternalRefresh();
    });

    // 先恢复用户偏好，再启动引擎：否则第一次查询会用错排序/数量，
    // 用户会看到列表闪一下再变。
    const prefs: PreferenceStore = new PreferenceStore(context);
    this.prefs = prefs;
    const ok: boolean = await prefs.initialize();
    // P3-07：每一项都在 await 返回后重新检查「用户是否已改过」，绝不拿旧持久化值覆盖
    // 冷启动异步读盘窗口内的用户操作；也避免重复赋值造成无关状态抖动。
    if (ok && !this.destroyed) {
      const persistedDisplay: number = await prefs.readDisplayCount(DEFAULT_DISPLAY_COUNT);
      if (!this.destroyed && !this.userSetDisplayCount) {
        this.displayCount = persistedDisplay;
      }
      const persistedSort: SortOrder = await prefs.readSortOrder(SortOrder.defaultOrder());
      if (!this.destroyed && !this.userSetSortOrder) {
        this.sortOrder = persistedSort;
      }
      const persistedFrecency: boolean = await prefs.readFrecencyEnabled(true);
      if (!this.destroyed && !this.userSetFrecency) {
        this.frecencyEnabled = persistedFrecency;
      }
      const persistedGuideShown: boolean = await prefs.readOnboardingGuideShown(false);
      if (!this.destroyed) {
        this.onboardingGuideShown = this.userMarkedGuideShown || persistedGuideShown;
        if (this.userMarkedGuideShown && !persistedGuideShown) {
          prefs.saveOnboardingGuideShown(true);
        }
      }
      const persistedRecent: string[] = await prefs.readRecentSearches();
      if (!this.destroyed && !this.userSetRecentSearches) {
        this.recentSearches = persistedRecent;
      }
      SearchRepository.setFrecencyEnabled(this.frecencyEnabled);
      if (this.userSetDisplayCount || this.userSetSortOrder || this.userSetFrecency) {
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
    this.userSetRecentSearches = true;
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
    this.userSetRecentSearches = true;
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
    this.userSetRecentSearches = true;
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
    this.searchPending = false;
    this.searchInFlight = false;
    this.userSearchInFlight = false;
    this.similarInFlight = false;
    this.userQueryReplayPending = false;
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
    if (this.rescanCooldownTimer >= 0) {
      clearTimeout(this.rescanCooldownTimer);
      this.rescanCooldownTimer = -1;
    }
    if (this.activationNoticeClearTimer >= 0) {
      clearTimeout(this.activationNoticeClearTimer);
      this.activationNoticeClearTimer = -1;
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
    // P1-09：输入变化后立刻失效旧选中/旧相似区，不等 20ms 防抖或结果返回；
    // 这样在结果到达前按 Enter/Space/Delete/Ctrl+K 不会作用在旧查询的 selectedItem 上。
    this.invalidateForUserSearch();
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

  /**
   * 用户发起新查询条件（输入、筛选、排序、根过滤、handoff）时立即失效旧态：
   * - selectedItem/selectedPath/selectedPaths/similarFocused 全部清空（P1-09）；
   * - 旧相似区立即收起并取消在途相似请求（P1-08 / P3-03）；
   * - 门禁推进，在途旧响应全部作废（P2-03）。
   * 只用于用户主动查询；扫描/水合/watcher 的后台刷新不得调用。
   */
  private invalidateForUserSearch(): void {
    this.similarSeq++;
    this.similarInFlight = false;
    this.similarCancelledRetries = 0;
    this.similarState = 'hidden';
    this.similarHits = [];
    this.similarFocused = false;
    this.selectedItem = null;
    this.selectedPath = '';
    this.selectedPaths = [];
    this.multiSelectAnchor = '';
    this.queryCalibratingHint = false;
    // 新用户查询开始：清掉上一轮搜索/相似错误提示，等待本轮结果重新判定。
    this.searchError = '';
    this.searchGate.invalidate();
    this.updateSearchPending();
  }

  /**
   * 仅当存在「用户发起的待防抖/在途/被作废待重放」搜索时为 true；后台刷新在途不算（不阻塞用户操作）。
   */
  private updateSearchPending(): void {
    if (this.destroyed) {
      this.searchPending = false;
      return;
    }
    if (this.searchTimer >= 0) {
      this.searchPending = true;
      return;
    }
    if (this.userQueryReplayPending) {
      this.searchPending = true;
      return;
    }
    this.searchPending = this.searchInFlight
      && this.userSearchInFlight
      && this.activeSearchSeq > 0
      && this.activeSearchSeq === this.searchGate.currentSeq();
  }

  /** 当前是否有用户发起的查询待防抖或在途（用于判断本地删除是否作废了用户查询，T14）。 */
  private isUserQueryPendingOrInFlight(): boolean {
    if (this.searchTimer >= 0) {
      return true;
    }
    return this.searchInFlight
      && this.userSearchInFlight
      && this.activeSearchSeq > 0
      && this.activeSearchSeq === this.searchGate.currentSeq();
  }

  /**
   * 用户查询待定/被作废待重放期间，选中项必须保持为空：
   * 不得在本地删除后自动挑旧查询列表里的行，也不得让旧行在重放搜索在途时变成可打开目标（T14）。
   */
  private shouldKeepSelectionEmpty(): boolean {
    return this.searchPending || this.userQueryReplayPending;
  }

  toggleSimilarSection(): void {
    // auto_fallback 是主结果为 0 的只读兜底提示（UI 不画 chevron）：点击/回车一律视为无操作。
    if (!SimilarListModel.isHeaderInteractive(this.similarState)) {
      return;
    }
    const next: SimilarSectionState = SimilarListModel.nextStateOnToggle(this.similarState);
    if (next === this.similarState) {
      return;
    }
    if (next === 'expanded') {
      this.similarCancelledRetries = 0;
      this.similarState = next;
      this.fetchSimilarHits(false);
    } else {
      this.similarSeq++;
      this.similarInFlight = false;
      this.similarCancelledRetries = 0;
      this.similarHits = [];
      this.similarState = next;
      this.similarFocused = false;
      this.reconcileSelectionWithVisible();
      // 取消在途相似加载后，补执行此前因避让它而合并的后台刷新（若有）。
      this.flushPendingBackgroundRefresh();
    }
  }

  /**
   * 拉取相似命中（P3-03 / P2-04 / P1-08）：
   * - `autoFallback=true`：主结果为 0 的自动兜底；0 命中回落 hidden，有命中进入 auto_fallback；
   * - `autoFallback=false`：手动展开/后台刷新；0 命中回落 collapsed，不得停留在空 expanded；
   * - 请求失败保持失败：保留已有相似命中并给出错误提示，不伪造空结果；
   * - 结果落定后先更新 similarHits/similarState，再对账选中，确保 selectedItem 不指向不可见旧项。
   *
   * T9：相似请求与主查询共用主 lane 的取消水位线。相似加载在途时后台主查询必须合并避让
   * （`similarInFlight`）；若仍被取消（只可能是主查询发起方非用户失效路径），保留用户的
   * 显式展开/兜底意图而不是折叠，并在无主查询在途时做一次有界补拉。
   */
  private fetchSimilarHits(autoFallback: boolean): void {
    if (this.destroyed) {
      return;
    }
    // 本方法会以新 simSeq 取代任何旧相似请求；旧请求晚到时因 simSeq 不匹配直接返回，不再改动标志。
    this.similarInFlight = false;
    if (!this.engineStarted || this.selectedCount === 0) {
      this.similarSeq++;
      this.similarHits = [];
      this.similarState = SimilarListModel.resolveAfterFetch(autoFallback, 0);
      this.similarFocused = false;
      this.reconcileSelectionWithVisible();
      return;
    }
    const simSeq: number = ++this.similarSeq;
    this.similarInFlight = true;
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
      this.searchGate.currentSeq(),
      0
    ).then((simResult) => {
      if (this.destroyed || simSeq !== this.similarSeq) {
        return;
      }
      this.similarInFlight = false;
      if (Boolean(simResult.cancelled)) {
        // T9：不能因被取消就把用户显式展开的相似区折叠（否则后续主结果看到 prev=collapsed 永不重拉）。
        // 保留 expanded / auto_fallback 意图：在途主查询会在 applyPrimaryResult 中按 prev 状态重新发起；
        // 无主查询在途时做一次有界补拉。
        if (this.similarState === 'expanded' || this.similarState === 'auto_fallback') {
          if (!this.searchInFlight && this.similarCancelledRetries < 1) {
            this.similarCancelledRetries += 1;
            this.fetchSimilarHits(autoFallback);
            return;
          }
        }
        this.flushPendingBackgroundRefresh();
        return;
      }
      const items: ResultItem[] = simResult.hits.map(
        (h: SearchHit): ResultItem => new ResultItem(h, false)
      );
      this.similarHits = items;
      // P3-03：以纯状态机落定，0 命中不会留在 expanded / auto_fallback。
      this.similarState = SimilarListModel.resolveAfterFetch(autoFallback, items.length);
      this.similarCancelledRetries = 0;
      // 相似结果成功落定（含失败后的重试成功）：清掉先前的搜索/相似错误提示。
      this.searchError = '';
      if (this.similarState === 'hidden' || this.similarState === 'auto_fallback') {
        this.similarFocused = false;
      }
      this.reconcileSelectionWithVisible();
      if (items.length > 0) {
        this.hydrateItems(items.slice(0, HYDRATE_MAX));
      }
      this.flushPendingBackgroundRefresh();
    }).catch((err: BusinessError) => {
      if (this.destroyed || simSeq !== this.similarSeq) {
        return;
      }
      this.similarInFlight = false;
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `similar search failed: ${e.code ?? 0} ${e.message ?? ''}`);
      // P2-04：保留既有相似命中（若有）；auto_fallback 且无命中时回落 hidden 让错误空态可见。
      if (autoFallback) {
        this.similarState = this.similarHits.length > 0 ? 'auto_fallback' : 'hidden';
      } else if (this.similarState === 'expanded' && this.similarHits.length === 0) {
        this.similarState = 'collapsed';
      }
      if (this.similarState === 'hidden' || this.similarState === 'auto_fallback') {
        this.similarFocused = false;
      }
      this.searchError = '相似结果加载失败，请稍后重试';
      this.searchErrorAt = Date.now();
      this.reconcileSelectionWithVisible();
      this.flushPendingBackgroundRefresh();
    });
  }

  refreshWatchedRoots(): void {
    if (this.destroyed || !this.engineStarted || this.rootWatcher === null) {
      return;
    }
    this.rootWatcher.refreshAllNow();
  }

  /**
   * 立即冲刷待执行的防抖搜索：以用户语义马上发起搜索（不自动打开任何结果；
   * 选中保持为空，直到新结果到达后按新列表对账，P1-09/T14）。
   */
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

  /** 当前真正可见的路径集合：主结果 + 相似结果（仅当相似区处于展开/兜底且确有命中时）。 */
  private visiblePaths(): string[] {
    const out: string[] = [];
    for (const h of this.hits) {
      out.push(h.path);
    }
    if (SimilarListModel.showsSimilarHits(this.similarState, this.similarHits.length)) {
      for (const s of this.similarHits) {
        out.push(s.path);
      }
    }
    return out;
  }

  private findVisibleItemByPath(path: string): ResultItem | null {
    if (path.length === 0) {
      return null;
    }
    const inHits = this.hits.find((it: ResultItem): boolean => it.path === path);
    if (inHits !== undefined) {
      return inHits;
    }
    if (SimilarListModel.showsSimilarHits(this.similarState, this.similarHits.length)) {
      const inSim = this.similarHits.find((it: ResultItem): boolean => it.path === path);
      if (inSim !== undefined) {
        return inSim;
      }
    }
    return null;
  }

  private findItemByPath(path: string): ResultItem | null {
    return this.findVisibleItemByPath(path);
  }

  /**
   * 选中态防御性不变量（P1-08）：
   * `selectedItem` / `selectedPath` / `selectedPaths` / `multiSelectAnchor` 必须全部落在当前
   * 真正可见的主结果 + 相似结果（仅当相似区可见时）之内；任何列表/相似态变化后都调用本方法对账。
   * 旧选中（如旧相似项）不在可见集时：主结果存在则选中首条，否则整体清空——绝不保留旧对象。
   */
  private reconcileSelectionWithVisible(): void {
    // T14：用户查询待防抖/在途/被作废待重放期间，选中项必须保持为空：
    // 本地删除或列表变化不得把旧查询列表里的行自动重新选成可打开目标。
    if (this.shouldKeepSelectionEmpty()) {
      this.selectedItem = null;
      this.selectedPath = '';
      this.selectedPaths = [];
      this.multiSelectAnchor = '';
      return;
    }
    const visible: string[] = this.visiblePaths();
    const visibleSet: Set<string> = new Set<string>(visible);
    if (visible.length === 0) {
      this.selectedItem = null;
      this.selectedPath = '';
      this.selectedPaths = [];
      this.multiSelectAnchor = '';
      this.similarFocused = false;
      return;
    }
    const keptPaths: string[] = this.selectedPaths.filter((p: string): boolean => visibleSet.has(p));
    if (keptPaths.length === 0) {
      if (this.hits.length > 0) {
        const first: ResultItem = this.hits[0];
        this.selectedPath = first.path;
        this.selectedItem = first;
        this.selectedPaths = [first.path];
        this.multiSelectAnchor = first.path;
      } else {
        // 主结果为 0（auto_fallback 等）：不把旧选中留在旧相似项上，也不强行自动选中。
        this.selectedPath = '';
        this.selectedItem = null;
        this.selectedPaths = [];
        this.multiSelectAnchor = '';
      }
      return;
    }
    this.selectedPaths = keptPaths;
    this.multiSelectAnchor = visibleSet.has(this.multiSelectAnchor)
      ? this.multiSelectAnchor
      : keptPaths[keptPaths.length - 1];
    let primaryPath: string = this.selectedPath;
    if (primaryPath.length === 0 || keptPaths.indexOf(primaryPath) < 0) {
      primaryPath = keptPaths[keptPaths.length - 1];
    }
    const item: ResultItem | null = this.findVisibleItemByPath(primaryPath);
    if (item !== null) {
      this.selectedPath = item.path;
      this.selectedItem = item;
      return;
    }
    // 极端防御：路径在可见集但对象已解析不到时，回退首条主结果或整体清空。
    if (this.hits.length > 0) {
      const first: ResultItem = this.hits[0];
      this.selectedPath = first.path;
      this.selectedItem = first;
      this.selectedPaths = [first.path];
      this.multiSelectAnchor = first.path;
    } else {
      this.selectedPath = '';
      this.selectedItem = null;
      this.selectedPaths = [];
      this.multiSelectAnchor = '';
    }
  }

  private syncMultiSelectWithList(): void {
    this.reconcileSelectionWithVisible();
  }

  /**
   * 本地摘除被删除/已不存在的路径（目录含子树前缀）：
   * - 推进本地门禁，使在途旧响应无法复活该路径（P2-03）；
   * - 同步摘除 hits/lastRawHits/similarHits 并修正计数；
   * - 若被删项正是选中项，优先落到同位置的下一条主结果，否则清空选中；
   * - 相似区被删空时不得停留在空 expanded/auto_fallback；
   * - T14：若删除作废了在途/待防抖的用户查询，进入用户语义重放待定态、保持选中为空，绝不自动挑旧行；
   * - 正常删除时保留仍可见的幸存多选路径（只把被删项从 selectedPaths 中剔除）；
   * - 最后按可见集对账选中不变量。返回是否真的移除了可见行或选中项。
   */
  private applyLocalDeletion(path: string, isDir: boolean): boolean {
    // T14：在推进门禁之前判断是否作废了用户查询；若是，记录待重放（searchPending 保持 true）。
    if (this.isUserQueryPendingOrInFlight()) {
      this.userQueryReplayPending = true;
    }
    this.searchGate.invalidate();
    this.similarSeq++;
    this.similarInFlight = false;
    this.similarCancelledRetries = 0;
    const clean: string = path.length > 1 ? path.replace(/\/+$/, '') : path;
    const prefix: string = `${clean}/`;
    const matchesDeleted = (p: string): boolean => p === clean || (isDir && p.startsWith(prefix));

    const prevCount: number = this.hits.length;
    const prevIndex: number = this.hits.findIndex((it: ResultItem): boolean => matchesDeleted(it.path));
    const nextHits: ResultItem[] = this.hits.filter((it: ResultItem): boolean => !matchesDeleted(it.path));
    const removedCount: number = prevCount - nextHits.length;
    this.lastRawHits = this.lastRawHits.filter((h: SearchHit): boolean => !matchesDeleted(h.path));
    const prevSimilarCount: number = this.similarHits.length;
    this.similarHits = this.similarHits.filter((it: ResultItem): boolean => !matchesDeleted(it.path));
    const removedSimilar: number = prevSimilarCount - this.similarHits.length;
    this.hits = nextHits;
    this.resultCount = nextHits.length;
    if (this.totalMatched > 0) {
      // totalMatched 是主结果命中总数：只扣主列表摘除的行数，不能把相似区的命中重复计入。
      this.totalMatched = Math.max(0, this.totalMatched - removedCount);
    }
    if (this.indexedCount > 0) {
      this.indexedCount = Math.max(0, this.indexedCount - removedCount);
    }

    let selectionRemoved: boolean = false;
    if (this.selectedPath.length > 0 && matchesDeleted(this.selectedPath)) {
      selectionRemoved = true;
      this.similarFocused = false;
      if (this.shouldKeepSelectionEmpty()) {
        // T14：用户查询待定/被作废重放期间不把旧查询列表里的下一条自动选成目标。
        this.selectedPath = '';
        this.selectedItem = null;
        this.selectedPaths = [];
        this.multiSelectAnchor = '';
      } else {
        // P3：保留仍存活的其它多选路径，只剔除被删项；active 行优先落到同位置下一条主结果。
        const survivingPaths: string[] = this.selectedPaths.filter(
          (p: string): boolean => !matchesDeleted(p)
        );
        if (nextHits.length > 0) {
          const nextIdx: number = Math.min(Math.max(0, prevIndex), nextHits.length - 1);
          const nextPath: string = nextHits[nextIdx].path;
          this.selectedPath = nextPath;
          this.selectedItem = nextHits[nextIdx];
          this.selectedPaths = survivingPaths.indexOf(nextPath) >= 0
            ? survivingPaths
            : [nextPath].concat(survivingPaths);
          this.multiSelectAnchor = nextPath;
        } else {
          // 主结果被删空：active 先清空；幸存路径若仍可见会由 reconcile 重新选为 active。
          this.selectedPath = '';
          this.selectedItem = null;
          this.selectedPaths = survivingPaths;
          this.multiSelectAnchor = survivingPaths.length > 0
            ? survivingPaths[survivingPaths.length - 1]
            : '';
        }
      }
    }
    if ((this.similarState === 'expanded' || this.similarState === 'auto_fallback')
      && this.similarHits.length === 0) {
      this.similarState = SimilarListModel.resolveAfterFetch(
        this.similarState === 'auto_fallback',
        0
      );
      this.similarFocused = false;
    }
    this.reconcileSelectionWithVisible();
    return removedCount > 0 || removedSimilar > 0 || selectionRemoved;
  }

  /**
   * 文件或目录移入回收站后（公开 API，供主列表与快删回调调用，P2-14）：
   * - 通知 Rust Overlay 隐藏该路径（含目录子树前缀）；
   * - 本地摘除并推进门禁，旧响应不能复活已删项；
   * - 通知状态观察者（Treemap 随 revision 刷新）；
   * - 合并一次后台重查修正计数（不抢用户防抖/在途查询）。
   */
  removeDeletedItem(path: string, isDir: boolean): void {
    if (this.destroyed) {
      return;
    }
    SearchRepository.removeIndexedPath(path, isDir);
    this.applyLocalDeletion(path, isDir);
    // Rust remove_indexed_path 同步 bump revision：转发最新状态让 Treemap 立即看到变化。
    this.notifyStatusListenersWithLatestStatus();
    // 后台重查一次修正 totalMatched/indexedCount（P2-03）；若用户查询待防抖/在途会自动合并（P3-05）。
    this.doSearch(false);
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
    // auto_fallback 的兜底提示头不可交互：键盘光标绝不停留在不可交互头上。
    if (this.similarFocused && !SimilarListModel.isHeaderInteractive(this.similarState)) {
      this.similarFocused = false;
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
      if (curRow < 0 && SimilarListModel.showsSimilarHits(this.similarState, simLen)) {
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

    let resolved: SimilarRowRef | null = SimilarListModel.resolveRow(nextRow, mapping);
    if (resolved !== null && resolved.kind === 'header'
      && !SimilarListModel.isHeaderInteractive(this.similarState)) {
      // auto_fallback（主结果 0 条的只读兜底提示）：上下键直接落到相邻相似命中上，
      // 避免第一次按 ↓ 只把光标停在不可回车/点击的提示头上。
      const skipRow: number = delta >= 0 ? nextRow + 1 : nextRow - 1;
      if (skipRow < 0 || skipRow >= totalRows) {
        return -1;
      }
      nextRow = skipRow;
      resolved = SimilarListModel.resolveRow(nextRow, mapping);
    }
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
      // 显示条数只是渲染规模，不是查询条件：不失效选中、不清用户防抖。
      // 若用户查询正在防抖/在途，等它按新 displayCount 落定即可。
      if (this.searchTimer >= 0 || (this.searchInFlight && this.userSearchInFlight)) {
        // 留给待完成的用户查询按新 displayCount 应用。
      } else if (this.lastRawHits.length > 0) {
        const visible: SearchHit[] = this.lastRawHits.slice(0, this.displayCount);
        this.applyHits(visible);
        this.reconcileSelectionWithVisible();
        this.scrollResetToken++;
      } else if (!this.searchInFlight) {
        this.doSearch(false);
      }
    }
    this.persistPrefs();
  }

  /**
   * 拉起系统 Picker 授权目录；返回是否已获得授权。
   * P1-07：授权成功后默认范围已就绪就立即启动扫描（不等目录页保存），
   * 这样用户取消范围抽屉或无改动保存都不会留下「已授权但引擎从未启动」的死状态。
   */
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
        if (this.destroyed || this.rootManager === null) {
          return false;
        }
      }
      this.syncSelection();
      if (ok && this.authorized) {
        // 首次授权：init 启动；重新授权：配置相同为 no-op，根变化则按新范围重扫。
        this.applyScanConfig(false);
      }
      return ok;
    };
    const pending: Promise<boolean> = run().finally(() => {
      this.authInFlight = null;
    });
    this.authInFlight = pending;
    return pending;
  }

  /**
   * 重新授权写权限并返回实际拿到的模式（P2-33）：'rw' | 'ro' | ''（取消/失败）。
   * RO 回退时 authorize 仍可能返回 true，必须用实际模式判断是否真的拿到写权限。
   */
  async reauthorizeForWrite(): Promise<string> {
    const ok: boolean = await this.authorizeRoot();
    if (!ok || this.rootManager === null) {
      return '';
    }
    return this.rootManager.hasWriteAccess() ? 'rw' : 'ro';
  }

  /** 当前授权是否可写（供删除等动作预先判断；RO 时返回 false）。 */
  hasWriteAccess(): boolean {
    return this.rootManager !== null && this.rootManager.hasWriteAccess();
  }

  /**
   * 撤销目录授权（P2-33 / P2-34 撤销入口，UI 已接线）：真正撤销系统持久化权限并清空本地授权与勾选，
   * 随后清空结果并通知引擎提交空索引（旧范围文件不再可搜）。
   * `rootManager.revoke()` 返回是否「系统权限已撤销 + 本地记录已清空」：
   * - 系统撤销失败：rootManager 保持原状态，sync 无变化，返回 false，UI 提示重试；
   * - 系统已撤销但本地记录清理失败：内存态已清空，仍须 sync 让界面/索引回到未授权，返回 false 供 UI 警告。
   * - `rootManager.revoke()` 抛错：直接返回 false 且不触碰任何本地状态（保持原授权/结果可继续使用）。
   */
  async revokeAuthorization(): Promise<boolean> {
    if (this.rootManager === null || this.destroyed) {
      return false;
    }
    let cleared: boolean = false;
    try {
      cleared = await this.rootManager.revoke();
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `revoke authorization failed: ${e.code ?? 0} ${e.message ?? ''}`);
      // 抛错视为撤销未发生：不 sync、不清结果/索引，保持原授权与原结果（返回 false 由 UI 提示重试）。
      return false;
    }
    if (this.destroyed || this.rootManager === null) {
      return false;
    }
    this.syncSelection();
    this.applyScanConfig(false);
    return cleared;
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
  /**
   * 接收来自全局快速搜索窗的交接（P2-06）：
   * 快搜不带主窗的目录/后缀过滤，handoff 必须先把主窗遗留的 `activeRootPath`、`extFilter`、
   * `customExts` 清空，再应用 payload 的关键词/胶囊/类型掩码并立即重查，保证结果与快搜一致。
   */
  applyHandoff(payload: HandoffPayload): void {
    this.activeRootPath = '';
    this.extFilter = [];
    this.customExts = [];
    this.query = payload.rawQuery;
    this.queryTokens = payload.tokens.slice();
    this.activeMask = payload.typeMask;
    this.searchError = '';
    this.doSearch(true);
  }

  /** 计算当前时刻禁止「重新扫描」的原因；'' 表示可以触发。 */
  private rescanBlockedReasonFor(now: number): string {
    if (!this.authorized) {
      return 'unauthorized';
    }
    if (this.selectedCount === 0) {
      return 'empty';
    }
    if (this.scanning) {
      return 'scanning';
    }
    if (this.rescanCooldownActive
      || (this.lastRescanAt > 0 && now - this.lastRescanAt < RESCAN_MIN_INTERVAL_MS)) {
      return 'throttled';
    }
    return '';
  }

  /** 重新计算 `rescanBlockedReason`（不改变正在生效的冷却计时）。 */
  private refreshRescanBlockedReason(): void {
    this.rescanBlockedReason = this.rescanBlockedReasonFor(Date.now());
  }

  /** 启动 800ms 重扫冷却：期间 `rescanCooldownActive` 为 true（响应式），到点自动复位。 */
  private startRescanCooldown(): void {
    this.rescanCooldownActive = true;
    if (this.rescanCooldownTimer >= 0) {
      clearTimeout(this.rescanCooldownTimer);
    }
    this.rescanCooldownTimer = setTimeout(() => {
      this.rescanCooldownTimer = -1;
      if (this.destroyed) {
        return;
      }
      this.rescanCooldownActive = false;
      this.refreshRescanBlockedReason();
    }, RESCAN_MIN_INTERVAL_MS) as number;
  }

  /**
   * 用户主动「重新扫描」：不做配置比对，强制重新遍历（P3-02）。
   *
   * 连点保护：扫描中、或距上次成功触发不足 800ms 冷却，直接返回 false 并把原因写入
   * `rescanBlockedReason`（'scanning' / 'throttled' / 'empty' / 'unauthorized' / 'failed'），
   * 由 UI 区分「无需提示」「中性提示」「真正失败」。
   *
   * **校准期间可以重扫**：名字阶段只有 1.5~6.4 秒，校准要 18~38 秒，把按钮在 30 多秒里锁死
   * 没有道理（这正是拆分两个阶段的目的）。换代会让旧校准线程在下一个批次边界自行退出。
   */
  rescan(): boolean {
    if (this.destroyed) {
      return false;
    }
    const now: number = Date.now();
    const blocked: string = this.rescanBlockedReasonFor(now);
    if (blocked.length > 0) {
      this.rescanBlockedReason = blocked;
      hilog.info(LOG_DOMAIN, LOG_TAG, `rescan ignored: ${blocked}`);
      return false;
    }
    const started: boolean = this.applyScanConfig(true);
    if (started) {
      this.lastRescanAt = now;
      this.startRescanCooldown();
      this.refreshRescanBlockedReason();
    } else {
      // 真正提交失败：明确告知（与 scanning/throttled 的「可解释无操作」区分）。
      this.rescanBlockedReason = 'failed';
    }
    return started;
  }

  /**
   * 唯一的扫描入口：冷启动、目录页返回、重新授权、重新扫描四条路径都收敛到这里。
   * 返回 true 表示确实向引擎提交了一轮新的扫描。
   *
   * 语义（P1-05 / P1-07 / P2-01 / P3-02）：
   * - 空范围（含引擎从未启动过）：无条件提交 `updateRoots([])` 清除旧索引，清空本地结果/门禁，
   *   标记「本轮扫描非成功」，通知状态观察者（Treemap 清空）—— 绝不保留本地假成功或可搜旧索引；
   * - 非空且范围/排除有变化：视为查询域失效 —— 立即清空旧结果与旧在途请求，提交新配置后立刻
   *   按新过滤重查；由于 Rust 新 store 在扫描提交前仍可能是旧索引，提交前的结果一律不上屏，
   *   等扫描结束（commit / 部分失败 commit）后再重查；全部根失败（旧 store 被保留）不重查；
   * - 非空且配置未变：引擎已启动则 no-op；引擎未启动（首次/重新授权）即使 appliedConfig 相同也必须启动；
   * - `appliedConfig` 只在原生调用成功后更新：提交失败时保持上次成功值，下次同配置仍会重试。
   */
  private applyScanConfig(force: boolean): boolean {
    if (this.destroyed || this.rootManager === null) {
      this.rescanBlockedReason = 'failed';
      return false;
    }
    const next: ScanConfig = this.rootManager.getScanConfig();

    if (next.isEmpty()) {
      // 空范围：无论引擎是否启动过都必须清掉引擎里的旧索引（P1-05）。
      if (this.rootWatcher !== null) {
        this.rootWatcher.stopAll();
      }
      let updateFailed: boolean = false;
      try {
        SearchRepository.updateRoots([], next.excludeNames, next.excludePaths);
      } catch (err) {
        const e = err as BusinessError;
        hilog.error(LOG_DOMAIN, LOG_TAG, `clear roots failed: ${e.code ?? 0} ${e.message ?? ''}`);
        updateFailed = true;
      }
      if (!updateFailed) {
        // 仅在原生清空成功后记录生效配置；失败时保持上次成功值，下次仍会重试清空。
        this.appliedConfig = next;
      }
      this.configCommitPending = false;
      this.deferredUserSearch = false;
      this.statusFailureCount = 0;
      this.scanning = false;
      this.calibrating = false;
      this.metaDone = 0;
      this.metaTotal = 0;
      this.failedCount = 0;
      // 清空范围不是一次成功扫描：必须显式置 false（P3-02，避免绿勾残留）。
      this.lastScanSucceeded = false;
      this.scanError = updateFailed ? '清空索引失败，请重试' : '';
      this.scanStartedAt = 0;
      this.calibrationStartedAt = 0;
      this.scanCostRecorded = true;
      this.clearResults();
      this.stopProgressPolling();
      // 通知 Treemap 等观察者：引擎索引已清空（revision 变化会驱动其重算/清空）。
      this.notifyStatusListenersWithLatestStatus();
      // T-P2-C：主索引作用域已清空 —— 作废旧快搜缓存，下次激活按当前查询重跑。
      QuickLauncherCoordinator.notifyIndexScopeChanged();
      this.refreshRescanBlockedReason();
      hilog.info(LOG_DOMAIN, LOG_TAG, 'scan config cleared (0 roots)');
      return false;
    }

    const applied: ScanConfig | null = this.appliedConfig;
    const configChanged: boolean = applied === null || !applied.equals(next);
    if (!force && this.engineStarted && !configChanged) {
      // 用户只进目录页看一眼又退出来：配置相同且引擎已在跑，不重复遍历整棵树。
      hilog.info(LOG_DOMAIN, LOG_TAG, `scan config unchanged (${next.describe()}), skip rescan`);
      return false;
    }

    if (this.engineStarted) {
      try {
        SearchRepository.updateRoots(next.roots, next.excludeNames, next.excludePaths, force);
      } catch (err) {
        const e = err as BusinessError;
        hilog.error(LOG_DOMAIN, LOG_TAG, `update roots failed: ${e.code ?? 0} ${e.message ?? ''}`);
        // 提交失败：appliedConfig 保持上次成功值，旧结果仍对应当前引擎配置；下次同配置会重试。
        this.scanError = '更新索引范围失败，请重试';
        this.lastScanSucceeded = false;
        this.rescanBlockedReason = 'failed';
        return false;
      }
      this.appliedConfig = next;
      if (configChanged) {
        // T-P2-C：作用域已成功提交给引擎 —— 作废旧快搜缓存（下次激活重跑当前查询）。
        QuickLauncherCoordinator.notifyIndexScopeChanged();
        // 查询域失效：旧范围结果立即清空，旧在途主/相似请求全部作废（P2-01 / P2-03）。
        this.configCommitPending = true;
        this.deferredUserSearch = true;
        this.clearResults();
        // 立即按新过滤（含已同步清掉的 activeRootPath 后的新查询）重查一次；
        // 该请求若在扫描提交前返回，结果会因 configCommitPending 被丢弃，待提交后重放。
        this.doSearch(true);
      }
      this.startProgressPolling();
    } else {
      // cacheDir 只在首次 init 时给：快照就知道该写哪儿了。
      // 用沙箱 cacheDir 而不是 hmdfs 路径 —— 后者单次 I/O 走 FUSE，慢两个数量级。
      try {
        SearchRepository.init(
          next.roots,
          next.excludeNames,
          next.excludePaths,
          this.cacheDir,
          this.filesDir,
          force
        );
      } catch (err) {
        const e = err as BusinessError;
        hilog.error(LOG_DOMAIN, LOG_TAG, `init engine failed: ${e.code ?? 0} ${e.message ?? ''}`);
        // 初始化失败：engineStarted/appliedConfig 保持原状（false/null），下次同配置仍会重试。
        this.scanError = '启动索引失败，请重试';
        this.lastScanSucceeded = false;
        this.rescanBlockedReason = 'failed';
        return false;
      }
      SearchRepository.setFrecencyEnabled(this.frecencyEnabled);
      this.engineStarted = true;
      this.appliedConfig = next;
      // 首次/重新启动即建立（或变更）主索引作用域：同样让快搜缓存失效，避免跨授权残留。
      QuickLauncherCoordinator.notifyIndexScopeChanged();
      this.configCommitPending = false;
      this.deferredUserSearch = false;
      this.startProgressPolling();
      // 启动即查一次，边扫边出结果（首次启动不是用户查询，不失效选中、不回顶）。
      this.doSearch(false);
    }

    if (this.rootWatcher !== null) {
      this.rootWatcher.syncRoots(sortScanRoots(next.roots, this.authorizedPath));
    }
    this.markScanStart();
    // 乐观置位：不等 NAPI 回调。点了「重新扫描」要立刻看到按钮置灰 + 转圈，
    // 否则会有几百毫秒的「点了没反应」。真实状态由轮询纠正。
    this.scanning = true;
    // 同步清掉上一代的校准显示：`begin_generation` 在 Rust 侧已经把它复位了，
    // 这里不跟上的话会有一次轮询（500ms）显示「索引中 · 校准 37%」这种自相矛盾的状态。
    this.calibrating = false;
    this.metaDone = 0;
    this.metaTotal = 0;
    this.failedCount = 0;
    this.statusFailureCount = 0;
    // 新一轮扫描开始：清掉上一轮的扫描错误提示（成功/失败由 observeStatus 重新结算）。
    this.scanError = '';
    // 新一轮扫描开始：上一轮的成功态不再代表「当前」；失败/成功由 observeStatus 结算。
    this.lastScanSucceeded = false;
    this.refreshRescanBlockedReason();
    hilog.info(LOG_DOMAIN, LOG_TAG, `scan config applied (${next.describe()})`);
    return true;
  }

  private clearResults(): void {
    this.similarSeq++;
    this.similarInFlight = false;
    this.similarCancelledRetries = 0;
    // 清空/重建列表由调用方决定后续查询；旧用户查询若需重放，由调用方以 doSearch(true) 重新发起。
    this.userQueryReplayPending = false;
    // P2-03：本地清空必须推进门禁，在途旧响应不得回填；同时取消所有待执行/合并中的搜索定时器。
    this.searchGate.invalidate();
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    if (this.pendingBgRefreshTimer >= 0) {
      clearTimeout(this.pendingBgRefreshTimer);
      this.pendingBgRefreshTimer = -1;
    }
    this.bgRefreshPending = false;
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
    this.searchError = '';
    this.updateSearchPending();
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
      // 根过滤指向的目录已不在索引范围：静默清空，随后由 applyScanConfig 按新范围重放查询（P2-01）。
      this.activeRootPath = '';
    }
    this.accessMode = this.rootManager.getAccessMode();
    this.mirrorActivationNotice();
    if (!this.authorized || this.selectedCount === 0) {
      this.clearResults();
      this.scanning = false;
      this.calibrating = false;
      this.metaDone = 0;
      this.metaTotal = 0;
      this.lastScanSucceeded = false;
      this.statusFailureCount = 0;
      this.stopProgressPolling();
      if (this.rootWatcher !== null) {
        this.rootWatcher.stopAll();
      }
    }
    this.refreshRescanBlockedReason();
  }

  /**
   * 把 rootManager 的瞬时激活失败提示镜像到可观察字段（P2-33）。
   *
   * 去重约定（与 Index.onActivationNoticeChanged 配合）：
   * - 同一来源提示只呈递一次（`lastMirroredActivationNotice` 记住已呈递值）；
   * - 字段在约 120ms 后自动清空，UI 的 @Monitor 收到「非空 → 空」后重置其本地去重状态；
   * - 来源本身清空（授权成功/撤销/下次激活成功）后，相同文案的新故障才会再次提示。
   */
  private mirrorActivationNotice(): void {
    if (this.rootManager === null) {
      return;
    }
    const source: string = this.rootManager.getActivationNotice();
    if (source.length === 0) {
      this.lastMirroredActivationNotice = '';
      if (this.activationNoticeClearTimer >= 0) {
        clearTimeout(this.activationNoticeClearTimer);
        this.activationNoticeClearTimer = -1;
      }
      if (this.activationNotice.length > 0) {
        this.activationNotice = '';
      }
      return;
    }
    if (source === this.lastMirroredActivationNotice) {
      return;
    }
    this.lastMirroredActivationNotice = source;
    this.activationNotice = source;
    if (this.activationNoticeClearTimer >= 0) {
      clearTimeout(this.activationNoticeClearTimer);
    }
    const shown: string = source;
    this.activationNoticeClearTimer = setTimeout(() => {
      this.activationNoticeClearTimer = -1;
      if (!this.destroyed && this.activationNotice === shown) {
        // UI 的 @Monitor 在非空时已安排轻提示；这里清空以允许同一文案在后续新故障中再次提示。
        this.activationNotice = '';
      }
    }, 120) as number;
  }

  private startProgressPolling(): void {
    if (this.progressTimer >= 0 || this.pageHidden || this.destroyed) {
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
   * 页面重新可见（P3-06）：恢复 500ms 状态轮询与根目录监听，做一次状态对账、浅刷新与后台重查。
   * 由 Index 的 onPageShow 调用；后台/隐藏期间不轮询、不挂 watcher，避免持续跨 NAPI 唤醒。
   */
  onPageShow(): void {
    if (this.destroyed) {
      return;
    }
    this.pageHidden = false;
    const appliedCfg: ScanConfig | null = this.appliedConfig;
    if (this.rootWatcher !== null && appliedCfg !== null && !appliedCfg.isEmpty()) {
      this.rootWatcher.syncRoots(sortScanRoots(appliedCfg.roots, this.authorizedPath));
    }
    if (this.engineStarted) {
      // 隐藏期间可能已扫完/校准结束/出错：先对账一次；observeStatus 会按需转发 Treemap 并重查。
      const status: EngineStatus = SearchRepository.status();
      if (status.revision >= 0) {
        this.observeStatus(status);
      }
      if (this.scanning || this.calibrating || this.configCommitPending) {
        // 若状态暂时读不到（revision<0），轮询会重试，连续失败阈值兜底进入错误态。
        this.startProgressPolling();
      }
    }
    // 回前台兜底浅刷新高频目录（hmdfs 跨进程复制可能丢 inotify 事件）。
    this.refreshWatchedRoots();
    if (this.bgRefreshPending || this.userQueryReplayPending) {
      this.flushPendingBackgroundRefresh();
    } else if (this.engineStarted && this.authorized && this.selectedCount > 0
      && !this.configCommitPending && !this.searchInFlight && !this.userSearchInFlight
      && this.searchTimer < 0) {
      // 后台刷新：不失效当前选中、不抢用户待防抖查询（P3-05）。
      this.doSearch(false);
    }
    this.refreshRescanBlockedReason();
  }

  /** 页面隐藏/退后台（P3-06）：暂停 500ms 轮询与 watcher；恢复时由 onPageShow 补状态与刷新。 */
  onPageHide(): void {
    if (this.destroyed) {
      return;
    }
    this.pageHidden = true;
    this.stopProgressPolling();
    if (this.rootWatcher !== null) {
      this.rootWatcher.stopAll();
    }
  }

  /**
   * 搜索并刷新列表。
   *
   * `userInitiated` 区分用户主动改条件（输入、筛选、排序、根过滤、handoff）与引擎推进
   * （扫描增量、校准完成、watcher 刷新、删除/水合校正）：
   * - 用户主动：立即失效旧选中/旧相似态（P1-09），清掉防抖与合并定时器，结果到达后回顶并收起相似区；
   * - 后台推进：不失效选中、不清用户防抖、不抢在用户请求之前；若用户查询待防抖/在途、动画保护期、
   *   配置变更窗口或页面隐藏，则只登记 `bgRefreshPending` 合并，等条件满足后再执行（P3-05）。
   */
  private doSearch(userInitiated: boolean = false): void {
    if (this.destroyed) {
      return;
    }
    if (userInitiated) {
      if (this.searchTimer >= 0) {
        clearTimeout(this.searchTimer);
        this.searchTimer = -1;
      }
      if (this.pendingBgRefreshTimer >= 0) {
        clearTimeout(this.pendingBgRefreshTimer);
        this.pendingBgRefreshTimer = -1;
      }
      this.bgRefreshPending = false;
      // 显式用户搜索即为被作废用户查询的重放（或全新查询）：清掉重放待定态。
      this.userQueryReplayPending = false;
      // P1-09：用户主动改条件/直接搜索时同步失效旧选中与旧相似区（输入路径已在 onQueryChanged 提前做过）。
      this.invalidateForUserSearch();
    } else {
      if (this.pageHidden || this.configCommitPending || this.searchTimer >= 0
        || this.userSearchInFlight || this.searchInFlight || this.similarInFlight
        || this.userQueryReplayPending) {
        // 后台刷新合并：绝不抢占/清掉用户防抖，不覆盖在途用户查询，
        // 也不在相似结果加载在途时发起新主查询取消它（T9），或在被作废用户查询待重放时抢跑（T14）。
        this.bgRefreshPending = true;
        return;
      }
    }
    if (!this.engineStarted) {
      this.searchInFlight = false;
      this.userSearchInFlight = false;
      this.updateSearchPending();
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
              // 重新走 doSearch(false)：若期间用户开始输入/查询在途，会再次合并而非抢占。
              this.doSearch(false);
            }
          }, guardMs - elapsed + 20) as number;
        }
        return;
      }
    }
    const startedAt: number = Date.now();
    const seq: number = this.searchGate.nextSeq();
    this.activeSearchSeq = seq;
    this.searchInFlight = true;
    this.userSearchInFlight = userInitiated;
    this.updateSearchPending();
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
      seq,
      0
    ).then((result: SearchResult) => {
      if (this.destroyed) {
        return;
      }
      const isActive: boolean = seq === this.activeSearchSeq;
      if (isActive) {
        this.searchInFlight = false;
        this.userSearchInFlight = false;
        this.updateSearchPending();
      }
      // P2-04 / P2-02：只接受门禁当前 seq 且未被取消的响应；旧请求不得覆盖新状态。
      if (!this.searchGate.shouldApply(result.seq, Boolean(result.cancelled))) {
        if (isActive) {
          this.flushPendingBackgroundRefresh();
        }
        return;
      }
      if (this.configCommitPending) {
        // P2-01：配置变更后新 store 尚未提交，旧索引结果不得上屏；提交后由 observeStatus 重放。
        if (userInitiated) {
          this.deferredUserSearch = true;
        }
        if (isActive) {
          this.flushPendingBackgroundRefresh();
        }
        return;
      }
      this.searchError = '';
      this.applyPrimaryResult(result, fullQuery, querySnapshot, userInitiated, startedAt);
      if (isActive) {
        this.flushPendingBackgroundRefresh();
      }
    }).catch((err: BusinessError) => {
      if (this.destroyed) {
        return;
      }
      const isActive: boolean = seq === this.activeSearchSeq;
      if (isActive) {
        this.searchInFlight = false;
        this.userSearchInFlight = false;
        this.updateSearchPending();
      }
      if (!isActive) {
        return;
      }
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `searchAsync failed: ${e.code ?? 0} ${e.message ?? ''}`);
      if (this.searchGate.currentSeq() === seq) {
        // P2-04：失败保持失败 —— 保留旧 hits 不清空列表，但立即结束 loading 并给出可观察错误。
        // 保持既有字段契约文案；Index toast 的「搜索失败：」前缀去重由 UI 侧避免拼成重复措辞（P3）。
        this.searchError = '搜索失败，请稍后重试';
        this.searchErrorAt = Date.now();
        this.searchCostMs = Math.max(0, Date.now() - startedAt);
        this.queryCalibratingHint = false;
      }
      this.flushPendingBackgroundRefresh();
    });
  }

  /** 执行一次待合并的后台刷新：仅在无用户查询/配置提交/页面隐藏等阻塞时启动。 */
  private flushPendingBackgroundRefresh(): void {
    if (this.destroyed) {
      return;
    }
    if (this.pageHidden || this.configCommitPending || this.searchTimer >= 0
      || this.userSearchInFlight || this.searchInFlight || this.similarInFlight) {
      return;
    }
    if (this.userQueryReplayPending) {
      // T14：被本地删除作废的用户查询以用户语义重放（保持 pending 直到本次结果落定）。
      this.bgRefreshPending = false;
      this.doSearch(true);
      return;
    }
    if (!this.bgRefreshPending) {
      return;
    }
    this.bgRefreshPending = false;
    this.doSearch(false);
  }

  /**
   * 把通过门禁的主搜索结果落到状态（P1-08 / P3-04）：
   * 先落定相似区状态（清掉不再成立的旧相似命中），再 applyHits 对账选中，最后按需拉相似命中。
   * 这样 `applyHits`/`reconcileSelectionWithVisible` 的可见集永远不含旧相似态，selectedItem 不会停留在旧相似项。
   */
  private applyPrimaryResult(
    result: SearchResult,
    fullQuery: string,
    querySnapshot: string,
    userInitiated: boolean,
    startedAt: number
  ): void {
    this.searchCostMs = Math.max(0, Date.now() - startedAt);
    this.totalMatched = result.totalMatched;
    const lowerQuery: string = fullQuery.toLowerCase();
    const hasMetaFilter: boolean = this.activeSizeRaw().length > 0
      || this.activeDmRaw().length > 0
      || lowerQuery.includes('size:')
      || lowerQuery.includes('dm:');
    // P3-04：即使 totalMatched === 0 也必须计算校准提示（空态由 ResultList 渲染）。
    this.queryCalibratingHint = Boolean(result.calibrating) && hasMetaFilter;
    this.lastRawHits = result.hits;
    const wasEmpty: boolean = this.hits.length === 0;
    const visible: SearchHit[] = result.hits.slice(0, this.displayCount);
    const now: number = Date.now();
    if (visible.length > 0 && (wasEmpty || (userInitiated && now - this.animBatchAt >= 260))) {
      this.animBatchAt = now;
      this.animBatch++;
    }

    // 1) 先推进相似区状态（P1-08）：旧 similarHits/similarState 不得参与随后的选中对账。
    const strictLiteral: boolean = hasStrictLiteralToken(querySnapshot);
    const hasPlainTerm: boolean = hasPlainNameTerm(querySnapshot);
    const canOfferSimilar: boolean = hasPlainTerm
      && SimilarListModel.canOfferSimilar(querySnapshot, strictLiteral);
    const prevSimilarState: SimilarSectionState = this.similarState;
    const nextSimilarState: SimilarSectionState = SimilarListModel.resolveAfterPrimary(
      prevSimilarState, canOfferSimilar, result.totalMatched, userInitiated
    );
    let needSimilarFetch: boolean = false;
    let autoFallback: boolean = false;
    if (nextSimilarState === 'hidden' || nextSimilarState === 'collapsed') {
      this.similarSeq++;
      this.similarInFlight = false;
      this.similarCancelledRetries = 0;
      this.similarHits = [];
      if (nextSimilarState === 'hidden') {
        this.similarFocused = false;
      }
    } else if (nextSimilarState === 'auto_fallback') {
      autoFallback = true;
      needSimilarFetch = true;
      // auto_fallback 只读兜底头不可交互：键盘光标不得停在其上。
      this.similarFocused = false;
      if (prevSimilarState !== 'expanded' && prevSimilarState !== 'auto_fallback') {
        // 新查询进入兜底：先清空旧相似命中；auto_fallback 乐观占位避免先闪通用空态（P3-03）。
        this.similarSeq++;
        this.similarInFlight = false;
        this.similarCancelledRetries = 0;
        this.similarHits = [];
      }
    } else {
      // expanded：后台刷新保持展开，稍后重新拉取相似命中。
      needSimilarFetch = true;
    }
    this.similarState = nextSimilarState;

    // 2) 再合并主命中并对账选中（可见集 = 新主结果 + 已落定的可见相似结果）。
    this.applyHits(visible);
    this.reconcileSelectionWithVisible();
    if (userInitiated) {
      this.similarFocused = false;
      this.scrollResetToken++;
    }

    // 3) 相似命中加载：auto_fallback 或 expanded 的后台刷新。
    if (needSimilarFetch) {
      this.similarCancelledRetries = 0;
      this.fetchSimilarHits(autoFallback);
    }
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
    this.userSetFrecency = true;
    this.frecencyEnabled = !this.frecencyEnabled;
    SearchRepository.setFrecencyEnabled(this.frecencyEnabled);
    this.persistPrefs();
    if (this.sortOrder.field === SORT_RELEVANCE && this.query.trim().length > 0) {
      // 常用度加权改变排序结果：按用户主动改排序处理（失效旧选中、回顶）。
      this.doSearch(true);
    }
  }

  clearFrecencyHistory(): void {
    SearchRepository.clearFrecency();
    if (this.sortOrder.field === SORT_RELEVANCE && this.query.trim().length > 0) {
      this.doSearch(true);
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

  /**
   * 相似结果独立列表的视口水合（P2-19）：与 hydrateVisible 同语义，作用在 `similarHits` 上。
   * 供 ResultList 的相似列表 onScrollIndex/onAppear 调用；只更新 size/mtime，不重排、不回顶。
   */
  hydrateSimilarVisible(start: number, end: number): void {
    if (this.similarHits.length === 0) {
      return;
    }
    const from: number = Math.max(0, start - HYDRATE_BUFFER);
    const to: number = Math.min(this.similarHits.length - 1, end + HYDRATE_BUFFER);
    const slice: ResultItem[] = [];
    for (let i = from; i <= to && slice.length < HYDRATE_MAX; i++) {
      slice.push(this.similarHits[i]);
    }
    this.hydrateItems(slice);
  }

  private hydrateItems(targets: ResultItem[]): void {
    const paths: string[] = [];
    for (const item of targets) {
      // 已确认的不用再问：省掉一次跨语言往返。
      if (!item.verified && paths.length < HYDRATE_MAX && paths.indexOf(item.path) < 0) {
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
    const missing: FileMeta[] = [];
    for (const m of metas) {
      byPath.set(m.path, m);
      // P2-05：ENOENT（notFound）不能只显示为 `--`，必须本地摘除幽灵行。
      if (m.notFound) {
        missing.push(m);
      }
    }
    let touched: number = 0;
    for (const item of targets) {
      const m: FileMeta | undefined = byPath.get(item.path);
      if (m === undefined || m.notFound) {
        continue;
      }
      // 失败条目也要写回：否则它保留旧值（若旧值是 0 就显示「0 B」）。
      // updateMeta 会按 failed 渲染成占位符。
      if (m.verified || m.failed) {
        item.updateMeta(m);
        touched++;
      }
    }
    if (missing.length > 0) {
      this.removeMissingRows(missing);
    }
    if (touched > 0) {
      hilog.info(LOG_DOMAIN, LOG_TAG, `hydrated ${touched}/${paths.length} visible rows`);
    }
  }

  /**
   * 水合发现 ENOENT（P2-05）：Rust 已在 hydrate 中把路径记入 Overlay 移除并同步推进 revision；
   * 这里按 kind 本地摘除（目录摘除整棵前缀）、失效在途门禁、刷新 Treemap 状态并合并一次后台重查。
   */
  private removeMissingRows(missing: FileMeta[]): void {
    for (const m of missing) {
      const item: ResultItem | null = this.findItemByPath(m.path);
      const isDir: boolean = item !== null ? item.isFolder : false;
      this.applyLocalDeletion(m.path, isDir);
    }
    hilog.info(LOG_DOMAIN, LOG_TAG, `removed ${missing.length} missing row(s) after hydrate`);
    // 通知 Treemap/其它状态观察者：Rust hydrate 已同步推进 revision 并失效缓存（即使本地无行可摘）。
    this.notifyStatusListenersWithLatestStatus();
    // 后台重查修正 totalMatched/indexedCount（不抢用户防抖/在途查询）。
    this.doSearch(false);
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
    // 同步右侧预览选中项（P1-08）：
    // - 优先保持当前选中路径，只要它仍可见（主结果；或相似区仍可见时的相似结果）；
    // - 否则主结果存在时落到第一条，完全不可见时交由对账清空 —— 绝不保留已不可见的旧对象。
    const kept: ResultItem | null = this.findVisibleItemByPath(this.selectedPath);
    if (kept !== null) {
      this.selectedItem = kept;
    } else if (next.length > 0 && !this.shouldKeepSelectionEmpty()) {
      // T14：用户查询待定/被作废重放期间不得自动挑旧行（新结果到达前选中保持为空）。
      this.selectedItem = next[0];
      this.selectedPath = next[0].path;
    } else {
      this.selectedItem = null;
      this.selectedPath = '';
    }
    // 对账 selectedPaths/selectedItem：旧相似选中若已不在可见集会被剔除（reconcileSelectionWithVisible）。
    this.syncMultiSelectWithList();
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

  /** 把一份有效状态快照转发给所有观察者（Treemap 等）；单个观察者异常不影响状态机。 */
  private forwardStatus(status: EngineStatus): void {
    for (const listener of this.statusListeners) {
      try {
        listener(status);
      } catch (_err) {
        // 观察者异常隔离
      }
    }
  }

  /**
   * 主动读取最新引擎状态并转发给观察者（Treemap）—— 用于删除/水合 ENOENT/空范围等
   * 不经过轮询的变更（P2-05 / P2-07 / P2-14）。revision < 0 的异常帧不转发。
   * 空闲时同时刷新本 VM 的 revision 基线，避免下一次轮询把同一变化再当新变化重查。
   */
  private notifyStatusListenersWithLatestStatus(): void {
    if (this.destroyed || this.statusListeners.length === 0) {
      return;
    }
    const status: EngineStatus = SearchRepository.status();
    if (status.revision < 0) {
      return;
    }
    if (!status.scanning && !status.calibrating && status.revision !== this.lastRevision) {
      this.lastRevision = status.revision;
      this.lastIndexedCount = status.count;
    }
    this.forwardStatus(status);
  }

  /**
   * watcher 浅刷新回调（P2-07 / P3-05）：先对账一次最新状态，转发 Treemap 并在 revision 变化时
   * 触发一次后台重查；status 暂时读不到时仍合并一次后台重查。
   * 注意：observeStatus 在 namesChanged 时已触发 doSearch(false)，不要重复触发。
   */
  private handleExternalRefresh(): void {
    if (this.destroyed) {
      return;
    }
    const status: EngineStatus = SearchRepository.status();
    if (status.revision >= 0) {
      const beforeRevision: number = this.lastRevision;
      const beforeCount: number = this.lastIndexedCount;
      this.observeStatus(status);
      const observedChange: boolean = beforeRevision >= 0
        && (status.revision !== beforeRevision || status.count !== beforeCount);
      if (!observedChange && !this.searchInFlight && !this.userSearchInFlight) {
        // revision 未变化/尚无基线（例如仅 Overlay 内容变化）：仍补一次合并式后台重查。
        this.doSearch(false);
      }
    } else {
      this.doSearch(false);
    }
  }

  /**
   * 状态读取连续异常（SearchRepository.status() 捕获异常返回 revision=-1）达到阈值：
   * 进入错误态并停止卡死的「扫描中」轮询（P2-13），保留可读错误供 UI 提示与重试。
   */
  private enterStatusFailureState(): void {
    this.statusFailureCount = 0;
    const wasBusy: boolean = this.scanning || this.calibrating || this.configCommitPending;
    this.scanning = false;
    this.calibrating = false;
    this.configCommitPending = false;
    this.deferredUserSearch = false;
    // 状态连续失败兜底进入错误态：结束「被作废用户查询待重放」的 pending 态（列表已空、选中为空）。
    this.userQueryReplayPending = false;
    this.lastScanSucceeded = false;
    this.failedCount = 0;
    if (this.scanError.length === 0) {
      this.scanError = '读取索引状态失败，请重试';
    }
    this.stopProgressPolling();
    this.refreshRescanBlockedReason();
    this.updateSearchPending();
    if (wasBusy) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, 'status polling failed repeatedly; scan state marked failed');
    }
  }

  /**
   * 扫描状态的唯一观察入口（轮询/页面恢复/watcher 驱动）。
   *
   * 在这里汇合：
   * 1. 连续异常帧（revision < 0）达到阈值 → 失败态并停止轮询（P2-13）；
   * 2. 名字变化（revision/count）→ 后台重查；扫描中同样转发状态给 Treemap；
   * 3. 命名空间结束 → 结算耗时/时间、结算 `lastScanSucceeded`/`scanError`/`failedCount`，
   *    并处理配置变更窗口的提交后重放（P2-01 / P2-13 / P3-02）；
   * 4. 元数据校准结束 → 再重查一次，让按大小/时间排序用上真值。
   *
   * 刷新时**不传 userInitiated** —— 引擎推进不是用户操作，列表要保持原地。
   */
  private observeStatus(status: EngineStatus): void {
    if (this.destroyed) {
      return;
    }
    // 原生层异常降级返回 revision = -1：累计连续失败帧，达到阈值进入错误态（不再永久卡「扫描中」）。
    if (status.revision < 0) {
      this.statusFailureCount += 1;
      if (this.statusFailureCount >= STATUS_FAILURE_THRESHOLD) {
        this.enterStatusFailureState();
      }
      return;
    }
    this.statusFailureCount = 0;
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
    this.failedCount = status.failedCount;
    const engineError: string = status.error;

    // 名字集合变了（新增/删除/改名）→ 必须重查，否则列表显示的是旧文件列表。
    // revision 是主判据（条目数不变也能发现改名），count 兜底。
    // 这里只用传入的这份快照，不再二次读取 —— 否则 count 与 revision 来自不同时刻。
    const namesChanged: boolean =
      this.lastRevision >= 0 &&
      (status.revision !== this.lastRevision || count !== this.lastIndexedCount);
    this.lastRevision = status.revision;
    this.lastIndexedCount = count;
    const scanFinished: boolean = wasScanning && !scanning;
    // 配置变更窗口在 !scanning 到达时即视为本轮扫描结束（成功/部分失败/全部失败）。
    const scanCompleted: boolean = scanFinished || (this.configCommitPending && !scanning);
    const calibrationDone: boolean = wasCalibrating && !calibrating;
    const allRootsFailed: boolean = engineError.indexOf('all roots failed') === 0;

    // P2-13：错误/部分失败可观察；正常扫描结束且无错误时清除旧错误。
    if (engineError.length > 0) {
      this.scanError = engineError;
    } else if (scanCompleted || calibrationDone) {
      this.scanError = '';
    }
    if (scanCompleted || calibrationDone) {
      // 正常成功 = 无错误且无失败条目；部分失败（failedCount>0 / partial scan）不算成功。
      this.lastScanSucceeded = engineError.length === 0 && status.failedCount === 0;
      if (!this.lastScanSucceeded && engineError.length === 0) {
        this.scanError = `部分文件读取失败（${status.failedCount} 项）`;
      }
    }

    if (scanning) {
      if (this.scanStartedAt === 0) {
        this.scanStartedAt = Date.now();
      }
      // 名字变了就后台刷新，但这是「引擎推进」不是用户操作 → 不回顶、不失效选中（P3-05 合并）。
      if (namesChanged) {
        this.doSearch(false);
      }
      // 扫描中同样转发状态（含 revision/校准进度）给 Treemap 等观察者（P2-07）。
      this.forwardStatus(status);
      return;
    }

    // 命名空间结束：结算耗时，并记下完成时刻给状态栏用。
    // 判定用 `wasScanning`：名字阶段结束才是「扫描用时」的语义终点；元数据校准还要再跑 18~38 秒。
    if (this.scanStartedAt > 0 && !this.scanCostRecorded && wasScanning) {
      this.scanCostMs = Math.max(1, Date.now() - this.scanStartedAt);
      this.scanCostRecorded = true;
      this.scanStartedAt = 0;
      if (!allRootsFailed) {
        // 全部根读取失败不算「扫描完成」，不更新完成时刻。
        this.lastScanAtMs = Date.now();
      }
      if (calibrating) {
        this.calibrationStartedAt = Date.now();
      }
      hilog.info(LOG_DOMAIN, LOG_TAG,
        `phase1 namespace scan finished in ${this.scanCostMs}ms, files=${count}`);
      if (!allRootsFailed && this.pendingOnboardingGuide && !this.onboardingGuideShown) {
        this.onboardingGuideTrigger += 1;
      }
    } else if (!wasCalibrating && calibrating && this.calibrationStartedAt === 0) {
      this.calibrationStartedAt = Date.now();
    }

    // 校准刚结束：结算校准耗时，并再查一次让按大小/时间排序换成本轮真值。
    if (calibrationDone) {
      this.calibrationCostMs = this.calibrationStartedAt > 0
        ? Math.max(1, Date.now() - this.calibrationStartedAt)
        : 0;
      this.calibrationStartedAt = 0;
      hilog.info(LOG_DOMAIN, LOG_TAG,
        `phase2 meta calibration finished in ${this.calibrationCostMs}ms (phase1=${this.scanCostMs}ms, verified=${status.metaDone}/${status.metaTotal})`);
    }

    // 扫描/配置提交后的重查决策：
    // - 配置变更窗口（configCommitPending）：扫描结束即窗口结束；部分失败（新 store 已提交）按延迟的
    //   用户查询语义重查；全部根失败（旧 store 被保留）绝不重查，保持已清空状态并展示 scanError。
    // - 普通扫描/后台增量：仅当不是全部根失败时重查（全部失败时旧 store 未变，无需重查）。
    let triggerSearch: boolean = false;
    let triggerUserInitiated: boolean = false;
    if (this.configCommitPending) {
      this.configCommitPending = false;
      const deferredUser: boolean = this.deferredUserSearch;
      this.deferredUserSearch = false;
      if (!allRootsFailed) {
        triggerSearch = true;
        // T14：配置提交后既重放被丢弃的用户查询，也重放被本地删除作废的用户查询。
        triggerUserInitiated = deferredUser || this.userQueryReplayPending;
      } else {
        // 全部根失败：旧 store 被保留、不重查；被作废的用户查询重放一并结束，保持空选中/空列表。
        this.userQueryReplayPending = false;
        this.updateSearchPending();
      }
    } else if ((wasScanning || namesChanged || calibrationDone) && !allRootsFailed) {
      // 关键：不传 userInitiated，列表保持在用户当前滚动位置，只是数据变新。
      triggerSearch = true;
      // 若此前有被本地删除作废、尚未重放的用户查询，本轮扫描/增量刷新以用户语义重放它（T14）。
      triggerUserInitiated = this.userQueryReplayPending;
    }
    if (triggerSearch) {
      this.doSearch(triggerUserInitiated);
    }
    // 转发给空间分布视图：校准进度的自动重算挂在列表已有的轮询上，零额外定时器。
    this.forwardStatus(status);
    // 扫描与元数据校准均结束后停止 500ms 轮询，避免空闲或后台期持续跨 NAPI 唤醒。
    if (!scanning && !calibrating) {
      this.stopProgressPolling();
    }
    this.refreshRescanBlockedReason();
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
    this.updateSearchPending();
  }
}
