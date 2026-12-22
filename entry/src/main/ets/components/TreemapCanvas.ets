import { common, ConfigurationConstant } from '@kit.AbilityKit';
import lazy { displaySync } from '@kit.ArkGraphics2D';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { UIUtils } from '@kit.ArkUI';
import { TreemapTile } from 'libfilesearch.so';
import {
  LOG_DOMAIN, LOG_TAG, TREEMAP_ANIM_MORPH, TREEMAP_ANIM_NONE, TREEMAP_ANIM_ZOOM_IN,
  TREEMAP_ANIM_ZOOM_OUT, TREEMAP_DRILL_COOLDOWN_MS, TREEMAP_MAX_SCALE
} from '../common/constants/AppConfig';
import { KIND_ALL } from '../common/constants/SearchKinds';
import { AppColor, AppSpace, AppText } from '../common/theme/AppTheme';
import { TreemapPalette } from '../common/theme/TreemapPalette';
import { formatSize } from '../common/util/FormatUtils';
import { FileActionService } from '../data/service/FileActionService';
import {
  normalizeWheelSteps, parentPathOf, screenToBase, shouldDrillByCoverage, shouldStepBack,
  TileRect, ViewPoint, ViewTransform
} from '../domain/TreemapViewport';
import { TreemapViewModel } from '../viewmodel/TreemapViewModel';
import { AnimTile, TreemapAnimator } from './TreemapAnimator';
import { ResultContextMenu } from './ResultContextMenu';

const DOUBLE_CLICK_MS: number = 320;
const LEAF_RADIUS: number = 7;

/**
 * 空间分布画布（双层 GPU 合成加速 + 6 层景深 + 全圆角统一 + 悬浮提示卡）：
 *
 * 1. **零重绘 GPU 缩放**：外层 Stack 用 ArkUI 原生 `.translate()` / `.scale()` 驱动滚轮缩放
 *    与下钻/退出缩放动画（displaySync 120Hz VSync 只更新 3 个 GPU 变换参数，底层 Canvas 0 重绘）；
 * 2. **双层分离 Canvas**：
 *    - 底层静态 Canvas：仅在切换目录 / 改指标 / 改深度 / 改过滤 / 尺寸变化时画 1 次；
 *    - 上层透明交互 Canvas：仅在悬停或选中变化时画 1~2 个高亮框（< 0.05ms）；
 * 3. **100% 统一圆角 + 6 层阶梯景深**：所有方块（含小方块）按自适应半径统一圆角绘制，
 *    父目录按 depth 0..5 递进圆角与透明阶梯，标题带左侧名称 + 右侧体积。
 */
@ComponentV2
export struct TreemapCanvas {
  @Require @Param vm: TreemapViewModel;
  @Param paintToken: number = 0;
  @Param animationToken: number = 0;
  @Param animationKind: number = TREEMAP_ANIM_NONE;
  @Param drillSourceRect: TileRect | null = null;
  @Param zoomResetToken: number = 0;
  @Param actionToken: number = 0;
  @Param actionKind: number = 0;
  @Param indexedRoots: string[] = [];
  @Event onInteract: () => void = (): void => {};
  @Event onRequestDeleteTile: (tile: TreemapTile) => void = (_tile: TreemapTile): void => {};

  private settings: RenderingContextSettings = new RenderingContextSettings(true);
  private staticCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.settings);
  private overlayCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.settings);
  private animator: TreemapAnimator = new TreemapAnimator();
  private vsync: displaySync.DisplaySync | null = null;
  private vsyncRunning: boolean = false;
  private cachedDark: boolean = false;
  private lastStaticKey: string = '';
  private lastOverlayKey: string = '';
  private lastAnimToken: number = 0;
  private lastFont: string = '';
  private bakedView: ViewTransform = { scale: 1, ox: 0, oy: 0 };
  private crispTimer: number = -1;
  private lastClickAt: number = 0;
  private lastClickId: string = '';
  private localHoveredId: string = '';
  /** 上一次从 ViewModel 同步过来的悬停 id（区分「VM 驱动的 Top 子项悬停」与「画布本地悬停」）。 */
  private lastVmHoveredId: string = '';
  private tileMap: Map<string, TreemapTile> = new Map<string, TreemapTile>();
  /**
   * 原始瓦片数组（脱离 V2 响应式代理）。
   * vm.tiles 是 @Trace 数组，每次下标访问都要过 Proxy；绘制 / 命中测试 / 穿层判定
   * 每帧要扫几百上千次，必须走原始数组。只在 paintToken 变化时刷新一次。
   */
  private rawTiles: TreemapTile[] = [];
  private topPaths: Set<string> = new Set<string>();
  /** 单次滚动手势锁：一次连续滚动（含惯性）最多只穿层 1 次，停手 180ms 后自动解锁。 */
  private gestureLocked: boolean = false;
  private gestureReleaseTimer: number = -1;

  /** GPU 合成层相机变换：只改这 3 个值即可 120Hz 硬件缩放平移，底层 Canvas 零像素重绘。 */
  @Local camScale: number = 1;
  @Local camTx: number = 0;
  @Local camTy: number = 0;

  /** 轻量玻璃悬浮提示卡状态。 */
  @Local tipVisible: boolean = false;
  @Local tipX: number = 0;
  @Local tipY: number = 0;
  @Local tipName: string = '';
  @Local tipMeta: string = '';
  @Local tipColor: string = TreemapPalette.other;

  /** 右键菜单的 builder 必须能观察到这里：V2 下 private 字段变化不会重建 @Builder。 */
  @Local menuTarget: TreemapTile | null = null;

  aboutToAppear(): void {
    this.cachedDark = this.readDarkMode();
    this.initVsync();
  }

  aboutToDisappear(): void {
    this.stopFrames();
    this.cancelCrispTimer();
    this.cancelGestureTimer();
    if (this.vsync !== null) {
      try {
        this.vsync.off('frame');
      } catch (_err) {
        // ignore
      }
      this.vsync = null;
    }
  }

  private initVsync(): void {
    try {
      const sync: displaySync.DisplaySync = displaySync.create();
      sync.setExpectedFrameRateRange({ expected: 120, min: 60, max: 120 });
      sync.on('frame', (_info: displaySync.IntervalInfo) => {
        this.onFrame();
      });
      this.vsync = sync;
    } catch (_err) {
      this.vsync = null;
    }
  }

  private rebuildTileMap(): void {
    const raw: TreemapTile[] = UIUtils.getTarget(this.vm.tiles);
    // 悬停/选中等只改重绘令牌的场景数组未换，直接复用，不重建几千项的索引。
    if (raw === this.rawTiles) {
      return;
    }
    this.rawTiles = raw;
    this.tileMap.clear();
    for (const tile of this.rawTiles) {
      this.tileMap.set(tile.id, tile);
    }
    this.topPaths.clear();
    const tops = UIUtils.getTarget(this.vm.topChildren);
    for (const item of tops) {
      this.topPaths.add(item.path);
    }
  }

  /* ---------------- 硬件 VSync 帧循环 ---------------- */

  private ensureFrames(): void {
    if (this.vsyncRunning) {
      return;
    }
    if (this.vsync !== null) {
      this.vsyncRunning = true;
      try {
        this.vsync.start();
      } catch (_err) {
        this.vsyncRunning = false;
        this.syncGpuCamera(Date.now());
      }
    } else {
      // 无 VSync 的降级路径：无法逐帧过渡，直接把 glow 落到目标值并补画覆盖层，避免悬停高亮永远不出现。
      this.animator.hoverGlow = this.animator.targetGlow;
      this.syncGpuCamera(Date.now());
      this.drawOverlayLayer();
    }
  }

  private stopFrames(): void {
    if (!this.vsyncRunning) {
      return;
    }
    this.vsyncRunning = false;
    if (this.vsync !== null) {
      try {
        this.vsync.stop();
      } catch (_err) {
        // ignore
      }
    }
  }

  private cancelGestureTimer(): void {
    if (this.gestureReleaseTimer >= 0) {
      clearTimeout(this.gestureReleaseTimer);
      this.gestureReleaseTimer = -1;
    }
  }

  /** 刷新手势结束检测：连续惯性滚动期间保持锁定，停手 180ms 后解锁，允许下一次操作进入下一层。 */
  private touchGestureLock(): void {
    this.cancelGestureTimer();
    this.gestureReleaseTimer = setTimeout((): void => {
      this.gestureReleaseTimer = -1;
      this.gestureLocked = false;
    }, 180) as number;
  }

  private cancelCrispTimer(): void {
    if (this.crispTimer >= 0) {
      clearTimeout(this.crispTimer);
      this.crispTimer = -1;
    }
  }

  /** 滚轮停手 220ms 后按当前缩放视口做 1 次矢量锐化重绘，连续滚轮期间绝不插队重画。 */
  private scheduleCrispRedraw(): void {
    this.cancelCrispTimer();
    this.crispTimer = setTimeout((): void => {
      this.crispTimer = -1;
      if (this.animator.animating) {
        return;
      }
      const cur: ViewTransform = this.animator.renderView(Date.now());
      if (Math.abs(cur.scale - this.bakedView.scale) < 0.06
        && Math.abs(cur.ox - this.bakedView.ox) < 1
        && Math.abs(cur.oy - this.bakedView.oy) < 1) {
        return;
      }
      this.bakedView = { scale: cur.scale, ox: cur.ox, oy: cur.oy };
      this.lastStaticKey = '';
      this.lastOverlayKey = '';
      this.drawStaticLayer(true);
      this.drawOverlayLayer();
      this.syncGpuCamera(Date.now());
    }, 220) as number;
  }

  private resetBakedView(): void {
    this.cancelCrispTimer();
    this.bakedView = { scale: 1, ox: 0, oy: 0 };
  }

  private syncGpuCamera(now: number): void {
    const view: ViewTransform = this.animator.renderView(now);
    const bs: number = this.bakedView.scale;
    this.camScale = view.scale / bs;
    this.camTx = (this.bakedView.ox - view.ox) * view.scale;
    this.camTy = (this.bakedView.oy - view.oy) * view.scale;
  }

  private onFrame(): void {
    const now: number = Date.now();
    const wasAnimating: boolean = this.animator.animating;
    const isMorphing: boolean = wasAnimating && this.animationKind === TREEMAP_ANIM_MORPH;
    const busy: boolean = this.animator.tick(now);

    this.syncGpuCamera(now);

    if (isMorphing) {
      this.drawMorphFrame(now);
    }
    if (wasAnimating && !this.animator.animating) {
      this.animator.commitRects(this.asAnimTiles());
      if (isMorphing) {
        this.lastStaticKey = '';
        this.drawStaticLayer(true);
      }
    }
    if (!this.animator.animating) {
      this.vm.onZoomChanged(this.animator.view.scale);
    }
    this.drawOverlayLayer();

    if (!busy) {
      this.stopFrames();
    }
  }

  /* ---------------- ViewModel 观察 ---------------- */

  @Monitor('paintToken')
  onPaintChanged(_monitor: IMonitor): void {
    this.cachedDark = this.readDarkMode();
    this.rebuildTileMap();
    // Top 子项悬停由 TreemapInspector 只改 vm.hoveredId（附带 paintToken）：这里同步本地悬停，
    // 并启动帧循环让 hoverGlow 过渡到 1 后真正画出高亮框；移出时同理淡出，避免残留旧 glow（P2-23）。
    const vmHoverId: string = this.vm.hoveredId;
    if (vmHoverId !== this.lastVmHoveredId) {
      this.lastVmHoveredId = vmHoverId;
      if (vmHoverId !== this.localHoveredId) {
        this.localHoveredId = vmHoverId;
        this.animator.targetGlow = vmHoverId.length > 0 ? 1 : 0;
      }
      this.ensureFrames();
    }
    // 如果本轮同步伴随了 animationToken 递增（穿层/切换指标），把静态绘制交给 onAnimationChanged
    // 在 resetBakedView() 之后只画 1 次，彻底消灭每次穿层白画 2 遍的 90ms 卡顿！
    if (this.vm.animationToken !== this.lastAnimToken) {
      return;
    }
    this.drawStaticLayer(false);
    this.drawOverlayLayer();
  }

  @Monitor('animationToken')
  onAnimationChanged(_monitor: IMonitor): void {
    this.lastAnimToken = this.animationToken;
    const kind: number = this.animationKind;
    if (kind === TREEMAP_ANIM_NONE) {
      return;
    }
    this.cachedDark = this.readDarkMode();
    this.rebuildTileMap();
    this.resetBakedView();
    if (kind === TREEMAP_ANIM_ZOOM_IN || kind === TREEMAP_ANIM_ZOOM_OUT) {
      this.tipVisible = false;
      this.drawStaticLayer(false);
      this.animator.beginZoom(kind, this.drillSourceRect,
        this.vm.viewportWidth, this.vm.viewportHeight);
      this.vm.onZoomChanged(1);
    } else {
      this.animator.beginMorph(this.asAnimTiles());
    }
    this.animator.commitRects(this.asAnimTiles());
    this.syncGpuCamera(Date.now());
    this.lastOverlayKey = '';
    this.drawOverlayLayer();
    this.ensureFrames();
  }

  @Monitor('zoomResetToken')
  onZoomReset(_monitor: IMonitor): void {
    this.resetBakedView();
    this.animator.resetCamera();
    this.vm.onZoomChanged(1);
    this.lastStaticKey = '';
    this.lastOverlayKey = '';
    this.drawStaticLayer(true);
    this.syncGpuCamera(Date.now());
    this.drawOverlayLayer();
  }

  @Monitor('actionToken')
  onAction(_monitor: IMonitor): void {
    const tile: TreemapTile | null = this.vm.selectedTile;
    if (tile === null) {
      return;
    }
    if (this.actionKind === 1) {
      this.openTile(tile);
    } else if (this.actionKind === 2) {
      this.previewTile(tile);
    }
  }

  /* ---------------- Layer 1: 静态画布（仅布局/过滤变化时画 1 次） ---------------- */

  private readDarkMode(): boolean {
    try {
      const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      return context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    } catch (_err) {
      return false;
    }
  }

  private computeStaticKey(width: number, height: number, dark: boolean): string {
    const count: number = this.rawTiles.length;
    const firstId: string = count > 0 ? this.rawTiles[0].id : '';
    const lastId: string = count > 0 ? this.rawTiles[count - 1].id : '';
    return `${width.toFixed(0)}x${height.toFixed(0)}|${dark ? 1 : 0}|${this.vm.currentRootPath}|${this.vm.metric}|${this.vm.maxDepth}|${this.vm.queryLower}|${this.vm.categoryMask}|${count}|${firstId}|${lastId}`;
  }

  private drawStaticLayer(force: boolean): void {
    const width: number = this.vm.viewportWidth;
    const height: number = this.vm.viewportHeight;
    const ctx: CanvasRenderingContext2D = this.staticCtx;
    if (width <= 0 || height <= 0 || ctx.width <= 0 || ctx.height <= 0) {
      return;
    }
    const dark: boolean = this.cachedDark;
    const key: string = this.computeStaticKey(width, height, dark);
    if (!force && key === this.lastStaticKey) {
      return;
    }
    this.lastStaticKey = key;
    const t0: number = Date.now();
    ctx.setTransform(1, 0, 0, 1, 0, 0);
    ctx.clearRect(0, 0, width, height);
    ctx.save();
    const s: number = this.bakedView.scale;
    const zoomed: boolean = s > 1.001;
    const vx0: number = this.bakedView.ox;
    const vy0: number = this.bakedView.oy;
    const vx1: number = vx0 + width / s;
    const vy1: number = vy0 + height / s;
    if (zoomed) {
      ctx.scale(s, s);
      ctx.translate(-vx0, -vy0);
    }
    const hasFilter: boolean = this.vm.queryLower.length > 0 || this.vm.categoryMask !== KIND_ALL;
    let curAlpha: number = 1;
    ctx.globalAlpha = 1;
    this.lastFont = '';
    for (const tile of this.rawTiles) {
      if (zoomed) {
        if (tile.x > vx1 || tile.y > vy1 || tile.x + tile.w < vx0 || tile.y + tile.h < vy0) {
          continue;
        }
        if (tile.w * s < 3 || tile.h * s < 3) {
          continue;
        }
      }
      if (tile.w < 3 || tile.h < 3) {
        continue;
      }
      const nextAlpha: number = (!hasFilter || this.matchesFilter(tile)) ? 1 : 0.24;
      if (nextAlpha !== curAlpha) {
        curAlpha = nextAlpha;
        ctx.globalAlpha = curAlpha;
      }
      if (tile.subdivided) {
        this.drawGroup(ctx, tile, { x: tile.x, y: tile.y, w: tile.w, h: tile.h }, dark);
      } else {
        this.drawLeaf(ctx, tile, { x: tile.x, y: tile.y, w: tile.w, h: tile.h }, dark);
      }
    }
    ctx.globalAlpha = 1;
    ctx.restore();
    const cost: number = Date.now() - t0;
    if (cost >= 12) {
      hilog.info(LOG_DOMAIN, LOG_TAG,
        `treemap slow static draw: ${cost}ms tiles=${this.rawTiles.length} scale=${s.toFixed(2)}`);
    }
  }

  private drawMorphFrame(now: number): void {
    const width: number = this.vm.viewportWidth;
    const height: number = this.vm.viewportHeight;
    const ctx: CanvasRenderingContext2D = this.staticCtx;
    if (width <= 0 || height <= 0 || ctx.width <= 0 || ctx.height <= 0) {
      return;
    }
    const dark: boolean = this.cachedDark;
    ctx.setTransform(1, 0, 0, 1, 0, 0);
    ctx.clearRect(0, 0, width, height);
    for (const tile of this.rawTiles) {
      const override: TileRect | null = this.animator.rectFor(tile.id, now);
      const rect: TileRect = override === null
        ? { x: tile.x, y: tile.y, w: tile.w, h: tile.h }
        : override;
      this.drawStaticTile(ctx, tile, rect, dark);
    }
  }

  /* ---------------- Layer 2: 极轻交互覆盖层（仅画 1~2 个框） ---------------- */

  private drawOverlayLayer(): void {
    const width: number = this.vm.viewportWidth;
    const height: number = this.vm.viewportHeight;
    const ctx: CanvasRenderingContext2D = this.overlayCtx;
    if (width <= 0 || height <= 0 || ctx.width <= 0 || ctx.height <= 0) {
      return;
    }
    const dark: boolean = this.cachedDark;
    const hoveredId: string = this.localHoveredId;
    const selectedId: string = this.vm.selectedTile !== null ? this.vm.selectedTile.id : '';
    const glow: number = this.animator.hoverGlow;
    const key: string = `${width.toFixed(0)}x${height.toFixed(0)}|${dark ? 1 : 0}|${this.bakedView.scale.toFixed(2)}|${hoveredId}|${selectedId}|${glow.toFixed(2)}`;
    if (key === this.lastOverlayKey) {
      return;
    }
    this.lastOverlayKey = key;

    ctx.setTransform(1, 0, 0, 1, 0, 0);
    ctx.clearRect(0, 0, width, height);
    ctx.save();
    if (this.bakedView.scale > 1.001) {
      ctx.scale(this.bakedView.scale, this.bakedView.scale);
      ctx.translate(-this.bakedView.ox, -this.bakedView.oy);
    }

    if (hoveredId.length > 0 && glow > 0.02) {
      const hov: TreemapTile | undefined = this.tileMap.get(hoveredId);
      if (hov !== undefined) {
        const r: number = this.tileRadius(hov);
        this.roundRectPath(ctx, hov.x, hov.y, hov.w, hov.h, r);
        if (!hov.subdivided) {
          ctx.fillStyle = dark
            ? `rgba(255, 255, 255, ${(0.11 * glow).toFixed(3)})`
            : `rgba(255, 255, 255, ${(0.30 * glow).toFixed(3)})`;
          ctx.fill();
        }
        if (hoveredId !== selectedId) {
          ctx.strokeStyle = dark
            ? `rgba(255, 255, 255, ${(0.58 * glow).toFixed(3)})`
            : TreemapPalette.rgba(TreemapPalette.base(hov.kind), 0.78 * glow);
          ctx.lineWidth = 1.5 / this.bakedView.scale;
          ctx.stroke();
        }
      }
    }

    if (selectedId.length > 0) {
      const sel: TreemapTile | undefined = this.tileMap.get(selectedId);
      if (sel !== undefined) {
        this.roundRectPath(ctx, sel.x, sel.y, sel.w, sel.h, this.tileRadius(sel));
        ctx.strokeStyle = TreemapPalette.accent;
        ctx.lineWidth = 2.2 / this.bakedView.scale;
        ctx.stroke();
      }
    }
    ctx.restore();
  }

  /* ---------------- 统一圆角与 6 层景深绘制原语 ---------------- */

  /** 统一圆角阶梯：外层目录 11 -> 8.5 -> 6.5 -> 5，所有叶子统一柔和圆角（含小方块）。 */
  private tileRadius(tile: TreemapTile): number {
    if (tile.subdivided) {
      if (tile.depth === 0) {
        return 11;
      }
      if (tile.depth === 1) {
        return 8.5;
      }
      if (tile.depth === 2) {
        return 6.5;
      }
      return 5;
    }
    return LEAF_RADIUS;
  }

  private matchesFilter(tile: TreemapTile): boolean {
    const needle: string = this.vm.queryLower;
    const nameOk: boolean = needle.length === 0 || tile.name.toLowerCase().includes(needle);
    const kindOk: boolean = this.vm.categoryMask === KIND_ALL
      || (tile.kind & this.vm.categoryMask) !== 0;
    return nameOk && kindOk;
  }

  private asAnimTiles(): AnimTile[] {
    const out: AnimTile[] = [];
    for (const tile of this.rawTiles) {
      out.push({ id: tile.id, x: tile.x, y: tile.y, w: tile.w, h: tile.h });
    }
    return out;
  }

  /** 仅在字体变化时写入 ctx.font，避免数百次重复触发 Skia CSS font 解析。 */
  private setFont(ctx: CanvasRenderingContext2D, font: string): void {
    if (this.lastFont !== font) {
      this.lastFont = font;
      ctx.font = font;
    }
  }

  private drawStaticTile(
    ctx: CanvasRenderingContext2D, tile: TreemapTile, rect: TileRect, dark: boolean
  ): void {
    if (rect.w < 3 || rect.h < 3) {
      return;
    }
    const matched: boolean = this.matchesFilter(tile);
    ctx.globalAlpha = matched ? 1 : 0.24;
    if (tile.subdivided) {
      this.drawGroup(ctx, tile, rect, dark);
    } else {
      this.drawLeaf(ctx, tile, rect, dark);
    }
    ctx.globalAlpha = 1;
  }

  /** 6 层阶梯景深父目录卡片 + 标题带左名称右体积。 */
  private drawGroup(
    ctx: CanvasRenderingContext2D, tile: TreemapTile, rect: TileRect, dark: boolean
  ): void {
    const radius: number = this.tileRadius(tile);
    this.roundRectPath(ctx, rect.x, rect.y, rect.w, rect.h, radius);

    // 随嵌套深度递进微调明度，让 6 层嵌套一眼分清父子层次。
    const step: number = Math.min(5, tile.depth);
    if (dark) {
      const shade: number = 32 - step * 3;
      ctx.fillStyle = `rgba(${shade}, ${shade + 6}, ${shade + 16}, ${(0.86 - step * 0.04).toFixed(2)})`;
      ctx.strokeStyle = `rgba(255, 255, 255, ${(0.11 - step * 0.012).toFixed(3)})`;
    } else {
      const luma: number = 255 - step * 4;
      ctx.fillStyle = `rgba(${luma}, ${luma}, ${Math.min(255, luma + 2)}, ${(0.86 - step * 0.03).toFixed(2)})`;
      ctx.strokeStyle = `rgba(15, 23, 42, ${(0.09 - step * 0.008).toFixed(3)})`;
    }
    ctx.fill();
    ctx.lineWidth = 1;
    ctx.stroke();

    if (!tile.hasHeader) {
      return;
    }
    const dotY: number = tile.hy + tile.hh / 2;
    ctx.fillStyle = TreemapPalette.rgba(TreemapPalette.base(tile.kind), 0.95);
    ctx.beginPath();
    ctx.arc(tile.hx + 8, dotY, tile.depth === 0 ? 3.2 : 2.6, 0, Math.PI * 2);
    ctx.fill();

    const fontSize: number = tile.depth === 0 ? 13 : 12;
    ctx.textBaseline = 'middle';

    // 标题带右侧体积：用 O(1) 估算宽度替代跨 Skia measureText，零同步测字开销。
    let showMetric: boolean = false;
    let metricWidth: number = 0;
    if (tile.hw >= 110) {
      const metricText: string = this.vm.metric === 0
        ? formatSize(tile.bytes)
        : `${tile.files} 项`;
      metricWidth = this.estimateTextWidth(metricText, 11.5);
      showMetric = tile.hw >= metricWidth + 70;
      if (showMetric) {
        this.setFont(ctx, '11.5px sans-serif');
        ctx.fillStyle = dark ? 'rgba(148, 163, 184, 0.88)' : 'rgba(71, 85, 105, 0.78)';
        ctx.fillText(metricText, tile.hx + tile.hw - metricWidth - 7, dotY);
      }
    }

    const nameMaxW: number = showMetric
      ? Math.max(12, tile.hw - metricWidth - 30)
      : Math.max(12, tile.hw - 22);
    this.setFont(ctx, `${tile.depth === 0 ? '500 ' : ''}${fontSize}px sans-serif`);
    ctx.fillStyle = dark ? TreemapPalette.textOnTileDark : TreemapPalette.textOnTileLight;
    ctx.fillText(this.fitTextFast(tile.name, nameMaxW, fontSize), tile.hx + 16, dotY);
  }

  /** 所有叶子块 100% 统一圆角（小方块按 w/2, h/2 自适应圆角，无直角割裂感）。 */
  private drawLeaf(
    ctx: CanvasRenderingContext2D, tile: TreemapTile, rect: TileRect, dark: boolean
  ): void {
    const steps: string[] = TreemapPalette.steps(tile.isOthers ? 0 : tile.kind, dark);
    this.roundRectPath(ctx, rect.x, rect.y, rect.w, rect.h, LEAF_RADIUS);

    if (tile.isOthers) {
      ctx.fillStyle = dark ? 'rgba(148, 163, 184, 0.20)' : 'rgba(148, 163, 184, 0.24)';
    } else if (rect.w < 56 || rect.h < 32) {
      // 中小方块保持 100% 统一圆角，但直填中段语义色，砍掉约 80% 渐变对象分配与跨桥开销。
      ctx.fillStyle = steps[1];
    } else {
      const gradient = ctx.createLinearGradient(
        rect.x, rect.y, rect.x + rect.w * 0.7, rect.y + rect.h
      );
      gradient.addColorStop(0, steps[0]);
      gradient.addColorStop(0.55, steps[1]);
      gradient.addColorStop(1, steps[2]);
      ctx.fillStyle = gradient;
    }
    ctx.fill();

    ctx.strokeStyle = dark ? 'rgba(255, 255, 255, 0.085)' : 'rgba(15, 23, 42, 0.07)';
    ctx.lineWidth = 0.8;
    ctx.stroke();

    if (rect.w >= 56 && rect.h >= 32) {
      const inset: number = Math.min(LEAF_RADIUS, Math.max(0, rect.w / 2 - 1),
        Math.max(0, rect.h / 2 - 1));
      if (inset >= 1.5 && rect.w > inset * 2 + 4) {
        ctx.beginPath();
        ctx.moveTo(rect.x + inset, rect.y + 0.5);
        ctx.lineTo(rect.x + rect.w - inset, rect.y + 0.5);
        ctx.strokeStyle = dark ? 'rgba(255, 255, 255, 0.14)' : 'rgba(255, 255, 255, 0.78)';
        ctx.lineWidth = 1;
        ctx.stroke();
      }
    }

    // 按方块面积 5 档自适应字号阶梯：小块也能尽量显示名称，深层大块醒目大方。
    if (rect.w >= 38 && rect.h >= 20) {
      let titleSize: number = 11;
      let titleWeight: string = '';
      let subSize: number = 10.5;
      let pad: number = 5;
      if (rect.w >= 360 && rect.h >= 180) {
        titleSize = 19;
        titleWeight = '600 ';
        subSize = 14;
        pad = 14;
      } else if (rect.w >= 220 && rect.h >= 110) {
        titleSize = 16;
        titleWeight = '500 ';
        subSize = 13;
        pad = 11;
      } else if (rect.w >= 110 && rect.h >= 56) {
        titleSize = 14;
        titleWeight = '500 ';
        subSize = 12;
        pad = 9;
      } else if (rect.w >= 56 && rect.h >= 28) {
        titleSize = 12.5;
        subSize = 11;
        pad = 7;
      }
      const textColor: string = dark ? TreemapPalette.textOnTileDark : TreemapPalette.textOnTileLight;
      ctx.fillStyle = textColor;
      ctx.textBaseline = 'top';
      this.setFont(ctx, `${titleWeight}${titleSize}px sans-serif`);
      ctx.fillText(this.fitTextFast(tile.name, rect.w - pad * 2, titleSize), rect.x + pad, rect.y + pad);
      if (rect.h >= pad * 2 + titleSize + subSize + 4) {
        this.setFont(ctx, `${subSize}px sans-serif`);
        ctx.fillStyle = dark ? 'rgba(226, 232, 240, 0.74)' : 'rgba(51, 65, 85, 0.78)';
        let detail: string = this.vm.metric === 0
          ? formatSize(tile.bytes)
          : `${tile.files} 项`;
        if (rect.w >= 200 && this.vm.metric === 0) {
          const totalBytes: number = Number(this.vm.totalBytes);
          const curBytes: number = Number(tile.bytes);
          if (Number.isFinite(totalBytes) && totalBytes > 0 && Number.isFinite(curBytes)) {
            detail = `${detail} · ${((curBytes / totalBytes) * 100).toFixed(1)}%`;
          }
        }
        ctx.fillText(this.fitTextFast(detail, rect.w - pad * 2, subSize), rect.x + pad,
          rect.y + pad + titleSize + 5);
      }
    }
  }

  private roundRectPath(
    ctx: CanvasRenderingContext2D, x: number, y: number, w: number, h: number, radius: number
  ): void {
    const r: number = Math.max(0, Math.min(radius, Math.min(w, h) * 0.42));
    ctx.beginPath();
    ctx.moveTo(x + r, y);
    ctx.lineTo(x + w - r, y);
    ctx.arcTo(x + w, y, x + w, y + r, r);
    ctx.lineTo(x + w, y + h - r);
    ctx.arcTo(x + w, y + h, x + w - r, y + h, r);
    ctx.lineTo(x + r, y + h);
    ctx.arcTo(x, y + h, x, y + h - r, r);
    ctx.lineTo(x, y + r);
    ctx.arcTo(x, y, x + r, y, r);
    ctx.closePath();
  }

  /** 纯 JS 字符宽度估算（ASCII 0.58em / CJK 1.0em），彻底消灭每帧上千次跨 Skia measureText 调用。 */
  private charWidth(code: number, fontSize: number): number {
    if (code <= 0x7F) {
      if (code === 32 || code === 46 || code === 105 || code === 108 || code === 73) {
        return fontSize * 0.34;
      }
      if (code >= 65 && code <= 90) {
        return fontSize * 0.68;
      }
      return fontSize * 0.56;
    }
    return fontSize * 1.02;
  }

  private estimateTextWidth(text: string, fontSize: number): number {
    let w: number = 0;
    for (let i: number = 0; i < text.length; i++) {
      w += this.charWidth(text.charCodeAt(i), fontSize);
    }
    return w;
  }

  private fitTextFast(text: string, maxWidth: number, fontSize: number): string {
    if (maxWidth <= 0 || text.length === 0) {
      return '';
    }
    let acc: number = 0;
    const limit: number = maxWidth - fontSize * 0.85;
    let cutAt: number = 0;
    for (let i: number = 0; i < text.length; i++) {
      acc += this.charWidth(text.charCodeAt(i), fontSize);
      if (acc <= limit) {
        cutAt = i + 1;
      }
      if (acc > maxWidth) {
        return cutAt > 0 ? text.substring(0, cutAt) + '…' : text.charAt(0) + '…';
      }
    }
    return text;
  }

  /* ---------------- 零拷贝命中测试与悬浮提示卡 ---------------- */

  private hitTileDirect(bx: number, by: number): TreemapTile | null {
    const tiles: TreemapTile[] = this.rawTiles;
    for (let i: number = tiles.length - 1; i >= 0; i--) {
      const tile: TreemapTile = tiles[i];
      if (tile.subdivided && tile.hasHeader) {
        if (bx >= tile.hx && bx < tile.hx + tile.hw && by >= tile.hy && by < tile.hy + tile.hh) {
          return tile;
        }
        continue;
      }
      if (bx >= tile.x && bx < tile.x + tile.w && by >= tile.y && by < tile.y + tile.h) {
        return tile;
      }
    }
    return null;
  }

  /** 滚轮穿层只进当前目录的直接子目录（depth === 0），保证一次手势严格只进 1 层。 */
  private findDirectChildDir(bx: number, by: number): TreemapTile | null {
    const tiles: TreemapTile[] = this.rawTiles;
    for (let i: number = tiles.length - 1; i >= 0; i--) {
      const tile: TreemapTile = tiles[i];
      if (!tile.isDir || tile.isOthers || tile.depth !== 0) {
        continue;
      }
      if (bx >= tile.x && bx < tile.x + tile.w && by >= tile.y && by < tile.y + tile.h) {
        return tile;
      }
    }
    return null;
  }

  private tileAt(x: number, y: number): TreemapTile | null {
    // 形变期间画面按 rectFor 的插值矩形绘制，而 rawTiles 仍是目标布局：按目标矩形命中会点错/点到空白（P3-12）。
    // 形变仅 180ms，直接禁用命中比用插值矩形做命中更安全（点击/悬停/右键都在此期间忽略）。
    if (this.animator.morphing) {
      return null;
    }
    const base: ViewPoint = screenToBase(this.animator.renderView(Date.now()), x, y);
    return this.hitTileDirect(base.x, base.y);
  }

  private isInTopChildren(id: string): boolean {
    return this.topPaths.has(id);
  }

  private updateTooltip(tile: TreemapTile | null, sx: number, sy: number): void {
    if (tile === null) {
      this.tipVisible = false;
      return;
    }
    const maxW: number = Math.max(220, this.vm.viewportWidth);
    const maxH: number = Math.max(120, this.vm.viewportHeight);
    const cardW: number = 216;
    const cardH: number = 52;
    this.tipX = sx + 14 + cardW > maxW ? Math.max(8, sx - cardW - 12) : sx + 14;
    this.tipY = sy + 14 + cardH > maxH ? Math.max(8, sy - cardH - 12) : sy + 14;
    if (this.tipName !== tile.name || !this.tipVisible) {
      this.tipName = tile.name;
      const totalBytes: number = Number(this.vm.totalBytes);
      const curBytes: number = Number(tile.bytes);
      const pct: string = (Number.isFinite(totalBytes) && totalBytes > 0 && Number.isFinite(curBytes))
        ? `${((curBytes / totalBytes) * 100).toFixed(1)}%`
        : '';
      this.tipMeta = pct.length > 0
        ? `${formatSize(tile.bytes)} · ${pct} · ${tile.files} 项`
        : `${formatSize(tile.bytes)} · ${tile.files} 项`;
      this.tipColor = TreemapPalette.base(tile.isOthers ? 0 : tile.kind);
      this.tipVisible = true;
    }
  }

  private hoverAt(x: number, y: number): void {
    if (this.animator.morphing) {
      return;
    }
    const hit: TreemapTile | null = this.tileAt(x, y);
    this.updateTooltip(hit, x, y);
    const nextId: string = hit === null ? '' : hit.id;
    if (nextId === this.localHoveredId) {
      return;
    }
    const prevWasTop: boolean = this.localHoveredId.length > 0 && this.isInTopChildren(this.localHoveredId);
    const nextIsTop: boolean = nextId.length > 0 && this.isInTopChildren(nextId);
    if (prevWasTop || nextIsTop) {
      const targetVmHover: string = nextIsTop ? nextId : '';
      this.vm.onHover(targetVmHover);
      this.lastVmHoveredId = targetVmHover;
    }
    // 无论 @Monitor 同步还是异步触发，都以本次真实指针命中为准：
    // 从 Top 子项移回普通瓦片时，vm.onHover('') 不能让刚命中的本地瓦片悬停被清掉。
    this.localHoveredId = nextId;
    this.animator.targetGlow = hit === null ? 0 : 1;
    this.ensureFrames();
  }

  private handleAxis(event: AxisEvent): void {
    if (event.action === AxisAction.NONE) {
      return;
    }
    if (event.action === AxisAction.END) {
      this.cancelGestureTimer();
      this.gestureLocked = false;
      return;
    }
    // 只要同一次甩动/惯性还在持续，就延后解锁；锁定期间忽略剩余惯性，确保一次手势最多跨 1 层。
    if (this.gestureLocked) {
      this.touchGestureLock();
      return;
    }
    if (this.animator.animating) {
      return;
    }
    const steps: number = normalizeWheelSteps(event.getVerticalAxisValue(), event.scrollStep ?? 0);
    if (steps === 0) {
      return;
    }
    this.applyWheelInput(event.x, event.y, steps);
  }

  private applyWheelInput(x: number, y: number, steps: number): void {
    this.tipVisible = false;
    const width: number = this.vm.viewportWidth;
    const height: number = this.vm.viewportHeight;
    const target: ViewTransform = this.animator.applyWheel(x, y, steps, width, height);
    this.ensureFrames();
    this.scheduleCrispRedraw();

    const base: ViewPoint = screenToBase(target, x, y);
    const hoveredTile: TreemapTile | null = this.hitTileDirect(base.x, base.y);
    const dir: TreemapTile | null = this.findDirectChildDir(base.x, base.y);
    const canDrill: boolean = dir !== null
      && dir.path.length > 0
      && dir.path !== this.vm.currentRootPath;
    const now: number = Date.now();
    const cooling: boolean = now - this.animator.lastDrillAt < TREEMAP_DRILL_COOLDOWN_MS;

    if (steps < 0 && canDrill && dir !== null
      && shouldDrillByCoverage(target.scale, dir.w, dir.h, width, height, cooling)) {
      this.animator.lastDrillAt = now;
      this.gestureLocked = true;
      this.touchGestureLock();
      const focusId: string = (hoveredTile !== null && !hoveredTile.isOthers && hoveredTile.id !== dir.id)
        ? hoveredTile.id
        : '';
      const originRect: TileRect = { x: dir.x, y: dir.y, w: dir.w, h: dir.h };
      this.vm.onSelect(dir);
      this.vm.setRootPath(dir.path, TREEMAP_ANIM_ZOOM_IN, focusId, originRect);
      return;
    }
    if (steps > 0) {
      this.animator.downSteps += steps;
      if (shouldStepBack(target.scale, this.animator.downSteps, cooling)) {
        const parent: string = parentPathOf(this.vm.currentRootPath, this.indexedRoots);
        this.animator.lastDrillAt = now;
        this.animator.downSteps = 0;
        this.gestureLocked = true;
        this.touchGestureLock();
        this.vm.setRootPath(parent, TREEMAP_ANIM_ZOOM_OUT);
      }
    } else if (steps < 0) {
      this.animator.downSteps = 0;
    }
  }

  /**
   * 视口尺寸变化（P2-24）：通知 VM 重排，并同步把相机夹回新视口范围、让 bakedView 失效。
   *
   * 缩窗时旧 origin 可能超出新宽高，绘制阶段的可见矩形裁剪会跳过全部瓦片导致整屏空白，
   * zoomScale 胶囊也还停在旧倍率。这里在重算（80ms 防抖）回来之前先按夹紧后的相机重画一帧：
   * - 相机本来就在 1× 全览且无动画：无需重画，等 vm.onViewportChanged 触发的重算帧即可；
   * - 放大/平移动画中：丢弃按旧尺寸计算的动画，夹紧 view/target，重置 bakedView 并按新视口重画，
   *   同时回写 zoomScale（若被夹回 1× 则胶囊同步消失）。
   */
  private handleViewportChange(oldWidth: number, oldHeight: number, newWidth: number, newHeight: number): void {
    this.vm.onViewportChanged(newWidth, newHeight);
    if (!Number.isFinite(newWidth) || !Number.isFinite(newHeight) || newWidth <= 0 || newHeight <= 0) {
      return;
    }
    if (Math.abs(oldWidth - newWidth) < 0.5 && Math.abs(oldHeight - newHeight) < 0.5) {
      return;
    }
    const prevView: ViewTransform = this.animator.renderView(Date.now());
    const wasAnimating: boolean = this.animator.animating;
    const wasTransformed: boolean = Math.abs(prevView.scale - 1) > 0.001
      || Math.abs(prevView.ox) > 0.5
      || Math.abs(prevView.oy) > 0.5
      || this.bakedView.scale > 1.001
      || Math.abs(this.bakedView.ox) > 0.5
      || Math.abs(this.bakedView.oy) > 0.5;
    const clamped: ViewTransform = this.animator.onViewportChanged(
      this.vm.viewportWidth, this.vm.viewportHeight, TREEMAP_MAX_SCALE);
    if (!wasAnimating && !wasTransformed) {
      this.syncGpuCamera(Date.now());
      return;
    }
    this.resetBakedView();
    this.vm.onZoomChanged(clamped.scale);
    this.lastStaticKey = '';
    this.lastOverlayKey = '';
    this.syncGpuCamera(Date.now());
    this.drawStaticLayer(true);
    this.drawOverlayLayer();
  }

  /* ---------------- 文件动作与右键菜单 ---------------- */

  private showToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 1500 });
    } catch (_err) {
      // ignore
    }
  }

  private async openTile(tile: TreemapTile): Promise<void> {
    if (tile.isOthers) {
      return;
    }
    if (tile.isDir) {
      this.vm.setRootPath(tile.path, TREEMAP_ANIM_ZOOM_IN);
      return;
    }
    if (!FileActionService.fileExists(tile.path)) {
      this.showToast('文件不存在，可能已被移动或删除');
      return;
    }
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.openFile(context, tile.path, false);
    if (!ok) {
      this.showToast('未找到可打开此文件的应用');
    }
  }

  private async previewTile(tile: TreemapTile): Promise<void> {
    if (tile.isOthers || tile.isDir || !FileActionService.fileExists(tile.path)) {
      return;
    }
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.previewFile(context, tile.path, tile.name);
    if (!ok) {
      this.showToast('该文件类型暂不支持系统快速预览');
    }
  }

  private async locateTile(tile: TreemapTile): Promise<void> {
    if (tile.isOthers) {
      return;
    }
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.locateParent(context, tile.path);
    if (!ok) {
      this.showToast('打开目录失败');
    }
  }

  private async copyTilePath(tile: TreemapTile): Promise<void> {
    if (tile.isOthers) {
      return;
    }
    const ok: boolean = await FileActionService.copyPath(tile.path);
    this.showToast(ok ? '已复制文件路径' : '复制路径失败');
  }

  private async shareTile(tile: TreemapTile): Promise<void> {
    if (tile.isOthers || tile.isDir) {
      return;
    }
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.shareFile(context, tile.path, tile.name);
    if (!ok) {
      this.showToast('拉起系统分享失败');
    }
  }

  @Builder
  private tileMenuFor(tile: TreemapTile) {
    ResultContextMenu({
      isFolder: tile.isDir,
      // 空间分布不提供「复制」文件动作；支持直接「删除」（复用主窗 V2 删除确认弹窗并自动刷新视图）。
      allowFileCopy: false,
      allowDelete: true,
      onOpen: () => {
        this.openTile(tile);
      },
      onPreview: () => {
        this.previewTile(tile);
      },
      onLocate: () => {
        this.locateTile(tile);
      },
      onCopyPath: () => {
        this.copyTilePath(tile);
      },
      onShare: () => {
        this.shareTile(tile);
      },
      onDelete: () => {
        this.onRequestDeleteTile(tile);
      },
    })
  }

  @Builder
  private tileMenu() {
    if (this.menuTarget !== null && this.menuTarget.isOthers) {
      Column({ space: 2 }) {
        Text(`其余 ${this.menuTarget.othersCount} 项`)
          .fontSize(AppText.caption)
          .fontColor(AppColor.textPrimary)
          .maxLines(1)
        Text('请进入父目录查看')
          .fontSize(AppText.micro)
          .fontColor(AppColor.textSecondary)
          .maxLines(1)
      }
      .padding(AppSpace.sm)
      .width(168)
    } else if (this.menuTarget !== null) {
      this.tileMenuFor(this.menuTarget)
    }
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // GPU 硬件变换层：滚轮缩放与下钻/退出动画全靠原生 GPU 合成，底层静态 Canvas 0 重绘。
      Stack() {
        Canvas(this.staticCtx)
          .width('100%')
          .height('100%')
          .onReady(() => {
            this.cachedDark = this.readDarkMode();
            this.rebuildTileMap();
            this.drawStaticLayer(true);
          })

        Canvas(this.overlayCtx)
          .width('100%')
          .height('100%')
          .hitTestBehavior(HitTestMode.None)
          .onReady(() => {
            this.lastOverlayKey = '';
            this.drawOverlayLayer();
          })
      }
      .width('100%')
      .height('100%')
      .scale({ x: this.camScale, y: this.camScale, centerX: 0, centerY: 0 })
      .translate({ x: this.camTx, y: this.camTy })

      // 轻量毛玻璃悬浮提示卡（鼠标滑过小方块也能直接看清名称与占比）。
      if (this.tipVisible) {
        Column({ space: 2 }) {
          Row({ space: 6 }) {
            Row()
              .width(7)
              .height(7)
              .borderRadius(3.5)
              .backgroundColor(this.tipColor)
            Text(this.tipName)
              .fontSize(AppText.caption)
              .fontWeight(FontWeight.Medium)
              .fontColor(AppColor.textPrimary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          Text(this.tipMeta)
            .fontSize(AppText.micro)
            .fontColor(AppColor.textSecondary)
            .maxLines(1)
        }
        .width(216)
        .padding({ left: 10, right: 10, top: 7, bottom: 7 })
        .borderRadius(10)
        .backgroundColor(AppColor.surface)
        .opacity(0.96)
        .border({ width: 0.6, color: AppColor.glassBorder })
        .shadow({ radius: 14, color: AppColor.sheetShadow, offsetY: 4 })
        .position({ x: this.tipX, y: this.tipY })
        .hitTestBehavior(HitTestMode.None)
      }
    }
    .width('100%')
    .height('100%')
    .clip(true)
    .backgroundColor(AppColor.surface)
    .onAreaChange((oldVal: Area, newVal: Area) => {
      this.handleViewportChange(
        Number(oldVal.width), Number(oldVal.height), Number(newVal.width), Number(newVal.height));
    })
    .onHover((isHover: boolean) => {
      if (!isHover) {
        this.tipVisible = false;
        if (this.localHoveredId.length > 0 && this.isInTopChildren(this.localHoveredId)) {
          this.vm.onHover('');
          this.lastVmHoveredId = '';
        }
        this.localHoveredId = '';
        this.animator.targetGlow = 0;
        this.ensureFrames();
      }
    })
    .onMouse((event: MouseEvent) => {
      // 形变期间按目标布局命中会点错：整段交互忽略，等待动画结束。
      if (this.animator.morphing) {
        if (event.action === MouseAction.Press && event.button === MouseButton.Right) {
          // 系统右键菜单仍会弹出：清空目标，避免展示上一块瓦片的陈旧菜单。
          this.menuTarget = null;
        }
        return;
      }
      if (event.action === MouseAction.Move || event.action === MouseAction.Hover) {
        this.hoverAt(event.x, event.y);
        return;
      }
      if (event.action === MouseAction.Press && event.button === MouseButton.Right) {
        this.tipVisible = false;
        const hit: TreemapTile | null = this.tileAt(event.x, event.y);
        this.menuTarget = hit;
        this.vm.onSelect(hit);
        this.onInteract();
        return;
      }
      if (event.action === MouseAction.Release && event.button === MouseButton.Left) {
        const hit: TreemapTile | null = this.tileAt(event.x, event.y);
        this.vm.onSelect(hit);
        this.onInteract();
        const now: number = Date.now();
        const id: string = hit === null ? '' : hit.id;
        if (now - this.lastClickAt <= DOUBLE_CLICK_MS
          && this.lastClickId.length > 0 && hit !== null && id === this.lastClickId) {
          this.lastClickAt = 0;
          this.lastClickId = '';
          this.openTile(hit);
        } else {
          this.lastClickAt = now;
          this.lastClickId = id;
        }
      }
    })
    .onAxisEvent((event: AxisEvent) => {
      this.handleAxis(event);
    })
    .bindContextMenu(this.tileMenu(), ResponseType.RightClick, {
      borderRadius: 12,
    })
  }
}
