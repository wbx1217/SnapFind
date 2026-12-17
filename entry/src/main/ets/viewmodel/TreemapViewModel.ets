import { EngineStatus, TreemapKindStat, TreemapResult, TreemapTile, TreemapTopItem } from 'libfilesearch.so';
import {
  LOG_DOMAIN, LOG_TAG, TREEMAP_ANIM_MORPH, TREEMAP_ANIM_NONE, TREEMAP_CALIBRATION_REFRESH_MS,
  TREEMAP_INSPECTOR_MIN_WIDTH
} from '../common/constants/AppConfig';
import { KIND_ALL } from '../common/constants/SearchKinds';
import { TREEMAP_MAX_SCALE } from '../common/constants/AppConfig';
import {
  chooseTreemapFallbackRoot, pathWithinRoots, TileRect
} from '../domain/TreemapViewport';
import { TreemapRepository } from '../data/repository/TreemapRepository';
import { SearchRepository } from '../data/repository/SearchRepository';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { UIUtils } from '@kit.ArkUI';

/**
 * 空间分布视图状态。
 *
 * V2 规则：UI 读到的每个字段都要 @Trace，且 `tiles` 这类数组必须整体替换才会
 * 驱动 Repeat/ForEach 刷新。Rust 已经按代次缓存聚合树，这里只负责节流重算、
 * 把 NAPI 结果分发给画布/详情栏，以及把动效意图告诉渲染层。
 */
@ObservedV2
export class TreemapViewModel {
  @Trace currentRootPath: string = '';
  @Trace metric: number = 0; // 0 = 体积，1 = 文件数
  @Trace maxDepth: number = 3;
  @Trace tiles: TreemapTile[] = [];
  @Trace kindStats: TreemapKindStat[] = [];
  @Trace topChildren: TreemapTopItem[] = [];
  @Trace totalBytes: string = '0';
  @Trace totalFiles: number = 0;
  /** 来自引擎快照的真实校准状态，不由「字节数是否为 0」推断。 */
  @Trace calibrating: boolean = false;
  @Trace selectedTile: TreemapTile | null = null;
  @Trace hoveredId: string = '';
  @Trace inspectorVisible: boolean = true;
  /** 搜索框输入的小写关键词：只做画布聚光高亮，不参与布局重算。 */
  @Trace queryLower: string = '';
  /** 左侧智能分类掩码，同样只影响高亮。 */
  @Trace categoryMask: number = KIND_ALL;
  @Trace viewportWidth: number = 0;
  @Trace viewportHeight: number = 0;
  @Trace active: boolean = false;
  /** 动效意图：渲染层用 @Monitor 观察 animationToken 后启动对应动画。 */
  @Trace animationKind: number = TREEMAP_ANIM_NONE;
  @Trace animationToken: number = 0;
  /** 重绘令牌：布局、选中、悬停、高亮任一变化都 +1，Canvas 用 @Monitor 观察它。 */
  @Trace paintToken: number = 0;
  /** 当前相机倍率，供工具栏显示「1.x× 重置」胶囊；由画布在滚轮缩放时回写。 */
  @Trace zoomScale: number = 1;
  /** 归位令牌：快捷键 0 / Esc / 胶囊点击后 +1，画布观察后重置相机。 */
  @Trace zoomResetToken: number = 0;
  /** 文件动作令牌：快捷键 Enter / Space 只发意图，实际打开与预览由画布执行。 */
  @Trace actionToken: number = 0;
  /** 动作种类：1 = 打开或下钻，2 = 快速预览。 */
  @Trace actionKind: number = 0;
  /** 下钻前选中瓦片的屏幕矩形，供缩放动效从原位置起步。 */
  @Trace drillSourceRect: TileRect | null = null;

  private recomputeTimer: number = -1;
  private lastAutoRefreshAt: number = 0;
  private lastCalibrating: boolean = false;
  /** 引擎索引代次：-1 表示尚未观察过，避免首次轮询误判成「索引刚变化」。 */
  private lastRevision: number = -1;
  /** 上一次重算时的索引条目数：范围清空/删空时即使 revision 未变也能发现 count→0。 */
  private lastCount: number = -1;
  private destroyed: boolean = false;
  private inspectorManual: boolean = false;
  private pendingFocusId: string = '';
  private animationListeners: ((kind: number) => void)[] = [];

  /** 页面进入/离开空间模式时调用；离开后不再重算，也不再响应校准刷新。 */
  setActive(active: boolean): void {
    if (this.destroyed || this.active === active) {
      return;
    }
    this.active = active;
    if (!active) {
      this.cancelPendingRecompute();
      return;
    }
    // 重新进入时以当前引擎状态为基线，避免下一次轮询的旧 revision 触发重复重算。
    this.lastRevision = -1;
    this.lastCount = -1;
    this.recompute(TREEMAP_ANIM_MORPH);
  }

  /** 视口尺寸变化（拖窗口 / 分栏切换）。Rust 缓存命中，重算只是布局遍历。 */
  onViewportChanged(width: number, height: number): void {
    if (!Number.isFinite(width) || !Number.isFinite(height) || width <= 0 || height <= 0) {
      return;
    }
    if (Math.abs(this.viewportWidth - width) < 1 && Math.abs(this.viewportHeight - height) < 1) {
      return;
    }
    this.viewportWidth = width;
    this.viewportHeight = height;
    this.scheduleRecompute(TREEMAP_ANIM_MORPH);
  }

  /**
   * 立即读取当前引擎状态并强制重算（P2-07 / P2-14）。
   *
   * watcher 浅刷新、快搜删除、范围保存/清空后调用；不依赖 500ms 轮询是否仍在运行。
   * 会按最新 `status.roots` 校验当前下钻根：失效则回退到 `''` 或仍有效的所属扫描根，
   * 不会停在空白瓦片 + 过期面包屑上。非激活态不跨 NAPI，仅重置基线，等 `setActive(true)` 重算。
   */
  refreshNow(): void {
    if (this.destroyed) {
      return;
    }
    if (!this.active) {
      this.lastRevision = -1;
      this.lastCount = -1;
      return;
    }
    this.lastAutoRefreshAt = Date.now();
    this.recompute(TREEMAP_ANIM_MORPH);
  }

  /** 窗口宽度变化只在用户未手动改过详情栏时自动收起/展开。 */
  onWindowWidthChanged(width: number): void {
    if (this.inspectorManual) {
      return;
    }
    this.inspectorVisible = width >= TREEMAP_INSPECTOR_MIN_WIDTH;
  }

  toggleInspector(): void {
    this.inspectorManual = true;
    this.inspectorVisible = !this.inspectorVisible;
  }

  /** 切换下钻目录。可选传入 focusId（穿层前光标正悬停的文件/子目录），进入新目录后自动选中保持焦点连续。 */
  setRootPath(
    path: string,
    animationKind: number = TREEMAP_ANIM_MORPH,
    focusId: string = '',
    sourceRect: TileRect | null = null
  ): void {
    if (path === this.currentRootPath) {
      return;
    }
    // 必须在 applyResult 换掉 tiles 之前留底。滚轮穿层可显式传入目标目录在全览中的原始方位矩形，
    // 其他入口（侧栏 / Top / 双击）按目标 path 找当前画布里的方块。
    let rect: TileRect | null = sourceRect;
    if (rect === null) {
      const source: TreemapTile | null = this.findTileById(path) ?? this.selectedTile;
      rect = source === null ? null : { x: source.x, y: source.y, w: source.w, h: source.h };
    }
    this.drillSourceRect = rect;
    this.pendingFocusId = focusId;
    this.currentRootPath = path;
    this.zoomScale = 1;
    this.recompute(animationKind);
  }

  setMetric(metric: number): void {
    const next: number = metric === 1 ? 1 : 0;
    if (next === this.metric) {
      return;
    }
    this.metric = next;
    this.recompute(TREEMAP_ANIM_MORPH);
  }

  setMaxDepth(depth: number): void {
    const next: number = Number.isFinite(depth)
      ? Math.max(1, Math.min(6, Math.floor(depth)))
      : this.maxDepth;
    if (next === this.maxDepth) {
      return;
    }
    this.maxDepth = next;
    this.recompute(TREEMAP_ANIM_MORPH);
  }

  /** 关键词变化只改高亮条件，不触发 NAPI。 */
  onQueryChanged(raw: string): void {
    const next: string = raw.trim().toLowerCase();
    if (next === this.queryLower) {
      return;
    }
    this.queryLower = next;
    this.markPaintDirty();
  }

  /** 智能分类变化只改高亮条件，不触发 NAPI。 */
  onCategoryChanged(mask: number): void {
    if (mask === this.categoryMask) {
      if (mask === KIND_ALL) {
        return;
      }
      this.categoryMask = KIND_ALL;
      this.markPaintDirty();
      return;
    }
    this.categoryMask = mask;
    this.markPaintDirty();
  }

  onHover(id: string): void {
    if (id === this.hoveredId) {
      return;
    }
    this.hoveredId = id;
    this.markPaintDirty();
  }

  onSelect(tile: TreemapTile | null): void {
    const nextId: string = tile === null ? '' : tile.id;
    const prevId: string = this.selectedTile === null ? '' : this.selectedTile.id;
    if (nextId === prevId && (tile === null) === (this.selectedTile === null)) {
      return;
    }
    this.selectedTile = tile;
    this.markPaintDirty();
  }

  /** 按路径选中当前画布中的对应项（供右侧 Top 子项单击联动）。 */
  selectByPath(path: string): void {
    const found: TreemapTile | null = this.findTileById(path);
    if (found !== null) {
      this.onSelect(found);
    }
  }

  /** 画布滚轮缩放时回写。量化到 0.1：否则每帧都改 @Trace，会让顶栏所在的整页 build 以 120Hz 重执行。 */
  onZoomChanged(scale: number): void {
    const next: number = Number.isFinite(scale)
      ? Math.max(1, Math.min(TREEMAP_MAX_SCALE, scale))
      : 1;
    const quantized: number = Math.round(next * 10) / 10;
    if (quantized === this.zoomScale) {
      return;
    }
    this.zoomScale = quantized;
  }

  requestZoomReset(): void {
    this.zoomResetToken++;
  }

  /** 快捷键 Enter：下钻目录或打开文件；动作由画布持有 UIContext，VM 只发意图。 */
  requestOpenSelected(): void {
    const tile: TreemapTile | null = this.selectedTile;
    if (tile === null || tile.isOthers) {
      return;
    }
    this.actionKind = 1;
    this.actionToken++;
  }

  /** 快捷键 Space：仅文件可快速预览。 */
  requestPreviewSelected(): void {
    const tile: TreemapTile | null = this.selectedTile;
    if (tile === null || tile.isOthers || tile.isDir) {
      return;
    }
    this.actionKind = 2;
    this.actionToken++;
  }

  /**
   * 转发 SearchViewModel 每次轮询到的引擎状态。
   *
   * 三个重算触发点：索引 revision 变化、校准结束瞬间、校准中每 1500ms 节流。
   * 首次观察只记基线（进入模式时 setActive 已重算过），避免重复跨 NAPI。
   * 没有自己的空闲定时器：页面不轮询时这里零开销。
   */
  onEngineStatus(status: EngineStatus): void {
    if (status.revision < 0 || !this.active || this.destroyed) {
      return;
    }
    const firstObservation: boolean = this.lastRevision < 0;
    const revisionChanged: boolean = !firstObservation && status.revision !== this.lastRevision;
    const countChanged: boolean = this.lastCount >= 0 && status.count !== this.lastCount;
    this.lastRevision = status.revision;
    this.lastCount = status.count;
    const calibrating: boolean = status.calibrating;
    const calibrationEnded: boolean = this.lastCalibrating && !calibrating;
    this.lastCalibrating = calibrating;
    // 首次观察也重算：setActive 时可能视口尚未就绪/状态尚不可读，否则首轮结果可能一直停在旧索引。
    if (firstObservation || revisionChanged || countChanged || calibrationEnded) {
      this.lastAutoRefreshAt = Date.now();
      this.recompute(TREEMAP_ANIM_MORPH);
      return;
    }
    if (!calibrating) {
      return;
    }
    const now: number = Date.now();
    if (now - this.lastAutoRefreshAt >= TREEMAP_CALIBRATION_REFRESH_MS) {
      this.lastAutoRefreshAt = now;
      this.recompute(TREEMAP_ANIM_MORPH);
    }
  }

  /** 渲染层注册动效回调；回调里不要同步调用 recompute，避免递归。 */
  onAnimation(listener: (kind: number) => void): void {
    this.animationListeners.push(listener);
  }

  destroy(): void {
    this.destroyed = true;
    this.cancelPendingRecompute();
    this.animationListeners = [];
  }

  private scheduleRecompute(animationKind: number): void {
    if (!this.active || this.destroyed) {
      return;
    }
    // 拖窗口会高频触发 onAreaChange，80ms 合并一次即可，避免跨 NAPI 风暴。
    if (this.recomputeTimer >= 0) {
      clearTimeout(this.recomputeTimer);
    }
    this.recomputeTimer = setTimeout((): void => {
      this.recomputeTimer = -1;
      if (!this.destroyed && this.active) {
        this.recompute(animationKind);
      }
    }, 80) as number;
  }

  private cancelPendingRecompute(): void {
    if (this.recomputeTimer >= 0) {
      clearTimeout(this.recomputeTimer);
      this.recomputeTimer = -1;
    }
  }

  private recompute(animationKind: number): void {
    if (this.destroyed || !this.active) {
      return;
    }
    // 参数变更的立即重算要撤销视口防抖排队的那一次，避免同帧跨两次 NAPI。
    this.cancelPendingRecompute();
    if (this.viewportWidth <= 0 || this.viewportHeight <= 0) {
      return;
    }
    const t0: number = Date.now();
    // 重算前读一次同一时刻的引擎状态：既用于更新 revision/count 基线，也用于校验下钻根是否仍在范围内。
    const status: EngineStatus = SearchRepository.status();
    const reliable: boolean = status.revision >= 0;
    const roots: string[] = reliable && status.roots !== undefined && status.roots !== null ? status.roots : [];
    let targetRoot: string = this.currentRootPath;
    if (reliable && !pathWithinRoots(targetRoot, roots)) {
      // 范围缩小 / 当前根被移除 / 全部范围清空：退回「全部目录」，避免请求一个已不存在的节点返回空布局。
      targetRoot = '';
    }
    let result: TreemapResult = TreemapRepository.computeTreemap(
      targetRoot,
      this.viewportWidth,
      this.viewportHeight,
      this.maxDepth,
      this.metric
    );
    if (reliable) {
      // 下钻的子目录被删除/改名/清空：原生返回空布局且 rootPath 仍指向旧路径 → 回退所属扫描根或「全部目录」。
      const empty: boolean = result.tiles.length === 0 && result.totalFiles === 0 && result.totalBytes === '0';
      const fallback: string = chooseTreemapFallbackRoot(targetRoot, roots, empty);
      if (fallback !== targetRoot) {
        targetRoot = fallback;
        result = TreemapRepository.computeTreemap(
          targetRoot,
          this.viewportWidth,
          this.viewportHeight,
          this.maxDepth,
          this.metric
        );
      }
    }
    const t1: number = Date.now();
    if (reliable) {
      this.lastRevision = status.revision;
      this.lastCount = status.count;
    }
    this.lastCalibrating = status.calibrating;
    this.applyResult(result);
    const t2: number = Date.now();
    if (t2 - t0 >= 12) {
      // 只记耗时与数量，不记任何路径。真机上看这条就能知道穿层卡在 NAPI 搬运还是状态更新。
      hilog.info(LOG_DOMAIN, LOG_TAG,
        `treemap slow recompute: napi=${t1 - t0}ms apply=${t2 - t1}ms tiles=${result.tiles.length}`);
    }
    this.notifyAnimation(animationKind);
  }

  private applyResult(result: TreemapResult): void {
    this.tiles = result.tiles;
    this.kindStats = result.kindStats;
    this.topChildren = result.topChildren;
    this.totalBytes = result.totalBytes;
    this.totalFiles = result.totalFiles;
    this.calibrating = result.calibrating;
    // 原生返回的 rootPath 已规范化，回写避免 VM 与画布面包屑不一致。
    this.currentRootPath = result.rootPath;

    // 优先恢复滚轮穿层前的焦点文件/子目录，让用户进入新目录后一眼接续刚才盯着的项。
    if (this.pendingFocusId.length > 0) {
      const focused: TreemapTile | null = this.findTileById(this.pendingFocusId);
      this.pendingFocusId = '';
      this.selectedTile = focused;
    } else if (this.selectedTile !== null) {
      const id: string = this.selectedTile.id;
      const kept: TreemapTile | null = this.findTileById(id);
      this.selectedTile = kept;
    }
    if (this.hoveredId.length > 0 && this.findTileById(this.hoveredId) === null) {
      this.hoveredId = '';
    }
    this.markPaintDirty();
    hilog.debug(LOG_DOMAIN, LOG_TAG, `treemap tiles=${this.tiles.length}`);
  }

  private markPaintDirty(): void {
    this.paintToken++;
  }

  private findTileById(id: string): TreemapTile | null {
    // 走原始数组：@Trace 数组的下标访问要过代理，几千项线性扫描会明显拖慢。
    const raw: TreemapTile[] = UIUtils.getTarget(this.tiles);
    for (const tile of raw) {
      if (tile.id === id) {
        return tile;
      }
    }
    return null;
  }

  private notifyAnimation(kind: number): void {
    if (kind === TREEMAP_ANIM_NONE) {
      return;
    }
    this.animationKind = kind;
    this.animationToken++;
    for (const listener of this.animationListeners) {
      listener(kind);
    }
  }
}
