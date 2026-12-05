import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { SearchHit } from 'libfilesearch.so';
import { LOG_DOMAIN, LOG_TAG, MAX_RESULTS, PROGRESS_POLL_MS, RESCAN_MIN_INTERVAL_MS, SEARCH_DEBOUNCE_MS } from '../common/constants/AppConfig';
import { KIND_ALL } from '../common/constants/SearchKinds';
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

  private rootManager: ScanRootManager | null = null;
  private destroyed: boolean = false;
  private engineStarted: boolean = false;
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

  async initialize(context: common.UIAbilityContext): Promise<void> {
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
   * 空查询那一次是对默认列表的排序，不代表「搜索」本身，耗时省略，
   * 否则用户会以为空查询也要花 5 ms。
   */
  resultMetaLabel(): string {
    if (this.query.trim().length === 0) {
      return `${this.resultCount} 项`;
    }
    return `${this.resultCount} 项 · ${formatDuration(this.searchCostMs)}`;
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
    if (next.isEmpty()) {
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
        SearchRepository.init(next.roots, next.excludeNames, next.excludePaths);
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
      this.observeProgress(status.scanning, status.count);
      // 版本号为主判据，count 作兜底：增量扫描下「删一条 + 加一条」的改名
      // 或只改 mtime 时条目数不变，只看 count 会让界面一直显示旧文件名。
      if (status.revision !== this.lastRevision || status.count !== this.lastIndexedCount) {
        this.lastRevision = status.revision;
        this.lastIndexedCount = status.count;
        this.doSearch();
      }
    }, PROGRESS_POLL_MS) as number;
  }

  private doSearch(userInitiated: boolean = false): void {
    const startedAt: number = Date.now();
    const hits: SearchHit[] = SearchRepository.search(
      this.query.trim(),
      this.activeMask,
      MAX_RESULTS
    );
    // 亚毫秒的搜索会被 Date.now() 抹成 0，抬到 1 才会显示「<1 ms」。
    this.searchCostMs = Math.max(1, Date.now() - startedAt);
    this.applyHits(hits);
    // 用户主动改条件才回顶；扫描推进时保持用户当前的位置。
    if (userInitiated) {
      this.scrollResetToken++;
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

  /** 提交扫描参数后开始计时；下一次 observeProgress 看到扫描结束就结算。 */
  private markScanStart(): void {
    this.scanStartedAt = Date.now();
    this.scanCostRecorded = false;
  }

  /**
   * 扫描状态的唯一观察入口（NAPI 回调与轮询共用）。
   *
   * 结算条件里带 `count > 0`：小目录树可能在两次轮询之间就扫完了，
   * 从没观察到 scanning=true，只靠状态翻转会永远记不到耗时。
   */
  private observeProgress(scanning: boolean, count: number): void {
    const wasScanning: boolean = this.scanning;
    this.scanning = scanning;
    this.indexedCount = count;
    if (scanning) {
      if (this.scanStartedAt === 0) {
        this.scanStartedAt = Date.now();
      }
      return;
    }
    if (this.scanStartedAt > 0 && !this.scanCostRecorded && (wasScanning || count > 0)) {
      this.scanCostMs = Math.max(1, Date.now() - this.scanStartedAt);
      this.scanCostRecorded = true;
      this.scanStartedAt = 0;
      hilog.info(LOG_DOMAIN, LOG_TAG, `scan finished in ${this.scanCostMs}ms, files=${count}`);
    }
  }

  private scheduleSearch(): void {
    if (this.searchTimer >= 0) {
      clearTimeout(this.searchTimer);
    }
    this.searchTimer = setTimeout(() => {
      this.doSearch(true);
    }, SEARCH_DEBOUNCE_MS) as number;
  }
}
