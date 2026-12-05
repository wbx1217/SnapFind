import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { EngineStatus, FileMeta, SearchHit } from 'libfilesearch.so';
import { LOG_DOMAIN, LOG_TAG, HYDRATE_BUFFER, HYDRATE_MAX, MAX_RESULTS, PROGRESS_POLL_MS, RESCAN_MIN_INTERVAL_MS, SEARCH_DEBOUNCE_MS, UPDATED_HOLD_MS } from '../common/constants/AppConfig';
import { KIND_ALL, SORT_NAME, SortOrder } from '../common/constants/SearchKinds';
import { ScanPhase } from '../common/model/ScanPhase';
import { SearchRepository } from '../data/repository/SearchRepository';
import { ResultItem } from '../data/model/ResultItem';
import { MERGE_DROP, MERGE_NEW, planMerge } from '../domain/ResultMerge';
import { ScanConfig } from '../domain/ScanConfig';
import { ScanRootManager } from '../domain/ScanRootManager';
import { formatDuration } from '../common/util/FormatUtils';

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
  @Trace scanning: boolean = false;
  @Trace indexedCount: number = 0;
  @Trace resultCount: number = 0;
  /** 本次搜索耗时（毫秒）。用户要能看到「搜索有多快」，而不是只能凭感觉。 */
  @Trace searchCostMs: number = 0;
  /** 上次扫描耗时（毫秒）。0 表示还没完成过一次扫描。 */
  @Trace scanCostMs: number = 0;
  @Trace authorized: boolean = false;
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

  /**
   * 元数据校准进度 0~100。
   *
   * 100 表示索引里每条 size/mtime 都是本轮 stat 出来的真值；
   * 小于 100 时列表显示的可能是上次启动留下的旧值 —— 界面必须让用户知道，
   * 但**不阻塞任何操作**（搜索、筛选、排序、打开都照常可用）。
   */
  @Trace progress: number = 100;

  /**
   * 进度条文案状态。与 progress 分开，是因为「已完成」需要停留一小会儿
   * 让用户看到「已是最新」，而不是数字跳到 100 就瞬间消失。
   */
  @Trace scanPhase: ScanPhase = ScanPhase.Idle;

  /** 命中总数（不受 MAX_RESULTS 截断）。用于「300 项（共 1247 项）」提示。 */
  @Trace totalMatched: number = 0;

  private rootManager: ScanRootManager | null = null;
  private destroyed: boolean = false;
  private engineStarted: boolean = false;
  /** 应用沙箱缓存目录，供 Rust 侧读写索引快照。空串表示禁用快照。 */
  private cacheDir: string = '';
  /** 上次真正提交给引擎的扫描参数，用于判断本次是否需要重扫。 */
  private appliedConfig: ScanConfig | null = null;
  private lastIndexedCount: number = -1;
  /** 上次看到的索引版本号：只看 count 会漏掉「改名 / 只改 mtime」这类净零变化。 */
  private lastRevision: number = -1;
  private progressTimer: number = -1;
  private searchTimer: number = -1;
  /** 本轮扫描的起始时刻；0 表示当前没有计时中的扫描。 */
  private scanStartedAt: number = 0;
  private scanCostRecorded: boolean = false;
  /** 上次「重新扫描」的点击时刻，用于节流（0 = 从未点过）。 */
  private lastRescanAt: number = 0;
  /** 上一轮的进度，用于判定是否跨过 25/50/75 节点再重查，避免每 500ms 重排一次。 */
  private lastProgressBucket: number = -1;
  /** 「已是最新」状态要显示多久再收起 pill。 */
  private doneTimer: number = -2;

  async initialize(context: common.UIAbilityContext): Promise<void> {
    // 快照固定放沙箱 cacheDir：它是「可重建数据」，系统空间紧张时允许清理，
    // 清掉也只是下次启动慢一点，语义正好对得上。
    this.cacheDir = context.cacheDir;
    this.rootManager = new ScanRootManager(context);
    await this.rootManager.initialize();
    if (this.destroyed || this.rootManager === null) {
      return;
    }
    this.syncSelection();
    if (!this.authorized) {
      // 未授权时不启动引擎；用户点顶部「目录」时再由 ensureAuthorized 拉起 Picker。
      // 不自动弹窗：弹窗盖住界面，用户还得先关掉才能看清应用长什么样。
      return;
    }
    this.applyScanConfig(false);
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

  destroy(): void {
    this.destroyed = true;
    if (this.progressTimer >= 0) {
      clearInterval(this.progressTimer);
      this.progressTimer = -1;
    }
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
    if (this.doneTimer >= -1) {
      clearTimeout(this.doneTimer);
      this.doneTimer = -2;
    }
  }

  onQueryChanged(value: string): void {
    this.query = value;
    this.scheduleSearch();
  }

  onFilterChanged(mask: number): void {
    this.activeMask = mask;
    this.doSearch(true);
  }

  /**
   * 标题栏副标题：一处收敛「授权 / 扫描中 / 已索引 / 范围」四种状态。
   *
   * 放在 ViewModel 而不是页面里，是因为它由状态推导而非布局决定；
   * 页面只负责把它塞进 titleBar，不再各自拼字符串。
   */
  statusLabel(): string {
    if (!this.authorized) {
      return '未选择索引目录';
    }
    const scope: string = `${this.selectedCount} 个目录`;
    if (this.scanning) {
      return `索引中 · 已处理 ${this.indexedCount} 个文件`;
    }
    const base: string = `已索引 ${this.indexedCount} 个文件 · ${scope}`;
    // 扫描耗时只在完成过一次扫描后才有意义，冷启动未扫时不要显示「0 ms」。
    return this.scanCostMs > 0 ? `${base} · 扫描 ${formatDuration(this.scanCostMs)}` : base;
  }

  /**
   * 筛选条右端的元信息：结果数 + 本次搜索耗时。
   *
   * 截断时把命中总数一起显示：「300 项（共 1247 项）」。
   * 只显示 300 会让用户以为真的只有 300 个，而搜索工具的正解是
   * 「加关键词缩小范围」——不告诉他总数，他就不知道还要不要继续加词。
   *
   * 空查询那一次是对默认列表的排序，不代表「搜索」本身，耗时省略，
   * 否则用户会以为空查询也要花 5 ms。
   */
  resultMetaLabel(): string {
    const truncated: boolean = this.totalMatched > this.resultCount;
    const countLabel: string = truncated
      ? `${this.resultCount} 项（共 ${this.totalMatched} 项）`
      : `${this.resultCount} 项`;
    if (this.query.trim().length === 0) {
      return countLabel;
    }
    return `${countLabel} · ${formatDuration(this.searchCostMs)}`;
  }

  /** 拉起 Picker 授权目录；成功后按默认范围扫描。返回是否已获得授权。 */
  async authorizeRoot(): Promise<boolean> {
    if (this.rootManager === null) {
      return false;
    }
    const ok: boolean = await this.rootManager.authorize();
    if (this.destroyed) {
      return false;
    }
    this.syncSelection();
    if (!ok) {
      return false;
    }
    this.applyScanConfig(false);
    return true;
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
   */
  rescan(): void {
    const now: number = Date.now();
    if (this.scanning || now - this.lastRescanAt < RESCAN_MIN_INTERVAL_MS) {
      hilog.info(LOG_DOMAIN, LOG_TAG, 'rescan ignored: scanning or throttled');
      return;
    }
    this.lastRescanAt = now;
    this.applyScanConfig(true);
  }

  /**
   * 唯一的扫描入口：冷启动、目录页返回、重新授权三条路径都收敛到这里。
   *
   * 配置与上次生效值相同就直接返回。用户只进目录页看一眼又退出来时，
   * 重扫是纯浪费：虽然增量扫描不再清空索引、列表不会闪，但整棵树仍要
   * 重新遍历一遍，没必要为「什么都没改」付这个 I/O。
   */
  private applyScanConfig(force: boolean): void {
    if (this.rootManager === null) {
      return;
    }
    const next: ScanConfig = this.rootManager.getScanConfig();
    // 未启动引擎且没有范围：保持现状，等用户授权后再拉起。
    // 但【已启动后清空范围】必须真的提交下去：用户把目录全取消是合法操作，
    // 若在这里 return，引擎会继续持有旧 roots，列表仍显示已取消目录里的文件。
    // 提交空 roots 后扫描无根可遍历，Rust 侧会走「无可遍历根」保护：
    // 保留旧索引、不提交删除，UI 至少不会看到假结果。
    if (next.isEmpty() && !this.engineStarted) {
      return;
    }
    const applied: ScanConfig | null = this.appliedConfig;
    if (!force && applied !== null && applied.equals(next)) {
      hilog.info(LOG_DOMAIN, LOG_TAG, `scan config unchanged (${next.describe()}), skip rescan`);
      return;
    }
    try {
      if (this.engineStarted) {
        SearchRepository.updateRoots(next.roots, next.excludeNames, next.excludePaths);
      } else {
        // cacheDir 只在首次 init 时给：快照就知道该写哪儿了。
        // 用沙箱 cacheDir 而不是 hmdfs 路径 —— 后者单次 I/O 走 FUSE，慢两个数量级。
        SearchRepository.init(
          next.roots,
          next.excludeNames,
          next.excludePaths,
          this.cacheDir
        );
        this.engineStarted = true;
        this.startProgressPolling();
        // 启动即查一次，边扫边出结果。
        this.doSearch();
      }
      // 只在提交成功后记录；失败时不更新，下次同配置还会重试。
      this.appliedConfig = next;
      this.markScanStart();
      // 乐观置位：不等 NAPI 回调。点了「重新扫描」要立刻看到按钮置灰 + 转圈，
      // 否则会有几百毫秒的「点了没反应」。真实状态由轮询/回调纠正。
      this.scanning = true;
      hilog.info(LOG_DOMAIN, LOG_TAG, `scan config applied (${next.describe()})`);
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `apply scan config failed: ${e.code}`);
    }
  }

  private syncSelection(): void {
    if (this.rootManager === null) {
      return;
    }
    this.authorized = this.rootManager.isAuthorized();
    this.authorizedPath = this.rootManager.getAuthorizedPath();
    this.selectedCount = this.rootManager.getSelectedCount();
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
      this.observeProgress(status);
    }, PROGRESS_POLL_MS) as number;
  }

  /**
   * 搜索并刷新列表。
   *
   * `userInitiated` 只控制一件事：要不要把列表滚回顶部。
   * 用户主动改条件（输入、改筛选、改排序）→ 回顶；
   * 引擎推进（扫描增量、校准完成）→ 保持在原位。
   */
  private doSearch(userInitiated: boolean = false): void {
    const startedAt: number = Date.now();
    const result = SearchRepository.search(
      this.query.trim(),
      this.activeMask,
      MAX_RESULTS,
      this.sortOrder
    );
    // 亚毫秒的搜索会被 Date.now() 抹成 0，抬到 1 才会显示「<1 ms」。
    this.searchCostMs = Math.max(1, Date.now() - startedAt);
    this.totalMatched = result.totalMatched;
    this.applyHits(result.hits);
    // 用户主动改条件才回顶；扫描推进、校准完成时保持用户当前的位置。
    if (userInitiated) {
      this.scrollResetToken++;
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
    if (this.sortOrder.field === field) {
      this.sortOrder = SortOrder.of(field, !this.sortOrder.asc);
    } else {
      // 名称 A→Z 符合直觉；大小与时间「大的、新的在前」才是用户要的。
      const asc: boolean = field === SORT_NAME;
      this.sortOrder = SortOrder.of(field, asc);
    }
    this.doSearch(true);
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
    const paths: string[] = [];
    for (let i = from; i <= to && paths.length < HYDRATE_MAX; i++) {
      const item: ResultItem = this.hits[i];
      // 已确认的不用再问：省掉一次跨语言往返。
      if (!item.verified) {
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
    for (const item of this.hits) {
      const m: FileMeta | undefined = byPath.get(item.path);
      if (m !== undefined && m.verified) {
        item.updateMeta(m.size, m.mtime);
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
    // 复用率是这条通路的验收指标：扫描期轮询应当全部 reuse、created=0。
    hilog.info(LOG_DOMAIN, LOG_TAG,
      `results new=${created} reuse=${reused} drop=${dropped} = ${next.length}`);
  }

  /**
   * 本轮扫描开始前索引里是否已有条目。
   *
   * 决定进度 pill 说「正在建立索引」（没有旧数据）还是
   * 「显示的是上次的数据」（有旧数据）。不能在扫描中途看当前 count ——
   * 首次安装时命名空间阶段很快就建出条目，那样会把 Building 误判成 Refreshing。
   */
  private hadEntriesBeforeScan: boolean = false;

  /** 提交扫描参数后开始计时；下一次 observeProgress 看到扫描结束就结算。 */
  private markScanStart(): void {
    this.scanStartedAt = Date.now();
    this.scanCostRecorded = false;
    // 基线必须现场问一次引擎，不能只看 lastIndexedCount：
    // 有快照时 Rust 在 initEngine 里就恢复了 20 万条，而首次轮询还没跑过，
    // lastIndexedCount 仍是初始值 -1，会把「有旧数据」误判成「首次建立」。
    this.hadEntriesBeforeScan = SearchRepository.status().count > 0;
  }

  /**
   * 扫描状态的唯一观察入口（轮询驱动）。
   *
   * 三件事在这里汇合：
   * 1. 进度条：只按 25/50/75 的档位推进，避免每 500ms 刷新一次数字闪屏；
   * 2. 名字变化：revision 或 count 变了就重查（否则新增/删除的文件不出现）；
   * 3. 校准完成：进度到 100 时**重新查一次并刷新数据，但不回顶**——
   *    用户要看到「已是最新」，但滚动位置不能动。
   */
  private observeProgress(status: EngineStatus): void {
    const scanning: boolean = status.scanning;
    const count: number = status.count;
    const progress: number = status.progress;
    const wasScanning: boolean = this.scanning;
    this.scanning = scanning;
    this.indexedCount = count;

    // 阶段判定看「扫描开始前有没有数据」，而不是「现在有几条」：
    // 首次安装时命名空间阶段很快就有了条目，用当前 count 判会把
    // 「正在建立索引」误报成「显示的是上次的数据」。
    if (scanning) {
      if (this.scanPhase !== ScanPhase.Building && this.scanPhase !== ScanPhase.Refreshing) {
        this.scanPhase = this.hadEntriesBeforeScan ? ScanPhase.Refreshing : ScanPhase.Building;
      }
    }

    const bucket: number = progress >= 75 ? 75 : progress >= 50 ? 50 : progress >= 25 ? 25 : 0;
    const crossedBucket: boolean = bucket !== this.lastProgressBucket;
    this.progress = progress;
    if (crossedBucket) {
      this.lastProgressBucket = bucket;
    }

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
      // 排序依赖元数据时，跨过档位就重查一次，让顺序逐步逼近正确。
      if (crossedBucket && this.sortOrder.dependsOnMeta()) {
        this.doSearch();
      }
      return;
    }

    // 扫描结束：结算耗时 + 刷新一次并把 pill 切到「已是最新」。
    if (this.scanStartedAt > 0 && !this.scanCostRecorded && (wasScanning || count > 0)) {
      this.scanCostMs = Math.max(1, Date.now() - this.scanStartedAt);
      this.scanCostRecorded = true;
      this.scanStartedAt = 0;
      hilog.info(LOG_DOMAIN, LOG_TAG, `scan finished in ${this.scanCostMs}ms, files=${count}`);
    }
    if (wasScanning || namesChanged) {
      // 关键：不传 userInitiated，列表保持在用户当前滚动位置，只是数据变新。
      this.doSearch();
      this.markUpdated();
    }
  }

  /** 扫描完成后短暂显示「已是最新」，然后收起 pill。 */
  private markUpdated(): void {
    this.scanPhase = ScanPhase.Updated;
    this.progress = 100;
    if (this.doneTimer >= -1) {
      clearTimeout(this.doneTimer);
    }
    this.doneTimer = setTimeout(() => {
      if (!this.destroyed && !this.scanning) {
        this.scanPhase = ScanPhase.Idle;
      }
      this.doneTimer = -2;
    }, UPDATED_HOLD_MS) as number;
  }

  private scheduleSearch(): void {
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
    }
    this.searchTimer = setTimeout(() => {
      // 与 progressTimer 一样的复位约定：执行完就把 id 清掉，
      // 避免后续 clearTimeout 一个已失效的 id。
      this.searchTimer = -1;
      this.doSearch(true);
    }, SEARCH_DEBOUNCE_MS) as number;
  }
}
