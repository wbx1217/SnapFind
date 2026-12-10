import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { displaySync } from '@kit.ArkGraphics2D';
import { TreemapTile } from 'libfilesearch.so';
import {
  TREEMAP_ANIM_MORPH, TREEMAP_ANIM_NONE, TREEMAP_ANIM_ZOOM_IN, TREEMAP_ANIM_ZOOM_OUT,
  TREEMAP_DRILL_COOLDOWN_MS
} from '../common/constants/AppConfig';
import { KIND_ALL } from '../common/constants/SearchKinds';
import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { TreemapPalette } from '../common/theme/TreemapPalette';
import { formatSize } from '../common/util/FormatUtils';
import { FileActionService } from '../data/service/FileActionService';
import {
  normalizeWheelSteps, parentPathOf, screenToBase, shouldDrillThrough, shouldStepBack,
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

  private settings: RenderingContextSettings = new RenderingContextSettings(true);
  private staticCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.settings);
  private overlayCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.settings);
  private animator: TreemapAnimator = new TreemapAnimator();
  private vsync: displaySync.DisplaySync | null = null;
  private vsyncRunning: boolean = false;
  private cachedDark: boolean = false;
  private lastStaticKey: string = '';
  private lastOverlayKey: string = '';
  private lastClickAt: number = 0;
  private lastClickId: string = '';
  private localHoveredId: string = '';
  private tileMap: Map<string, TreemapTile> = new Map<string, TreemapTile>();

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
    this.tileMap.clear();
    for (const tile of this.vm.tiles) {
      this.tileMap.set(tile.id, tile);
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
      this.syncGpuCamera(Date.now());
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

  private syncGpuCamera(now: number): void {
    const view: ViewTransform = this.animator.renderView(now);
    this.camScale = view.scale;
    this.camTx = -view.ox * view.scale;
    this.camTy = -view.oy * view.scale;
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
    // 仅在悬停光强未收敛时更新极轻的交互覆盖层（只画 1~2 个框）。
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
    if (this.vm.hoveredId !== this.localHoveredId) {
      this.localHoveredId = this.vm.hoveredId;
      this.animator.targetGlow = this.localHoveredId.length > 0 ? 1 : 0;
    }
    this.drawStaticLayer(false);
    this.drawOverlayLayer();
  }

  @Monitor('animationToken')
  onAnimationChanged(_monitor: IMonitor): void {
    const kind: number = this.animationKind;
    if (kind === TREEMAP_ANIM_NONE) {
      return;
    }
    this.cachedDark = this.readDarkMode();
    this.rebuildTileMap();
    if (kind === TREEMAP_ANIM_ZOOM_IN || kind === TREEMAP_ANIM_ZOOM_OUT) {
      this.tipVisible = false;
      this.drawStaticLayer(true);
      this.animator.beginZoom(kind, this.drillSourceRect,
        this.vm.viewportWidth, this.vm.viewportHeight);
      this.vm.onZoomChanged(1);
    } else {
      this.animator.beginMorph(this.asAnimTiles());
    }
    this.animator.commitRects(this.asAnimTiles());
    this.syncGpuCamera(Date.now());
    this.drawOverlayLayer();
    this.ensureFrames();
  }

  @Monitor('zoomResetToken')
  onZoomReset(_monitor: IMonitor): void {
    this.animator.resetCamera();
    this.vm.onZoomChanged(1);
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
    const count: number = this.vm.tiles.length;
    const firstId: string = count > 0 ? this.vm.tiles[0].id : '';
    const lastId: string = count > 0 ? this.vm.tiles[count - 1].id : '';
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
    ctx.setTransform(1, 0, 0, 1, 0, 0);
    ctx.clearRect(0, 0, width, height);
    for (const tile of this.vm.tiles) {
      this.drawStaticTile(ctx, tile, { x: tile.x, y: tile.y, w: tile.w, h: tile.h }, dark);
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
    for (const tile of this.vm.tiles) {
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
    const key: string = `${width.toFixed(0)}x${height.toFixed(0)}|${dark ? 1 : 0}|${hoveredId}|${selectedId}|${glow.toFixed(2)}`;
    if (key === this.lastOverlayKey) {
      return;
    }
    this.lastOverlayKey = key;

    ctx.setTransform(1, 0, 0, 1, 0, 0);
    ctx.clearRect(0, 0, width, height);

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
          ctx.lineWidth = 1.5;
          ctx.stroke();
        }
      }
    }

    if (selectedId.length > 0) {
      const sel: TreemapTile | undefined = this.tileMap.get(selectedId);
      if (sel !== undefined) {
        this.roundRectPath(ctx, sel.x, sel.y, sel.w, sel.h, this.tileRadius(sel));
        ctx.strokeStyle = TreemapPalette.accent;
        ctx.lineWidth = 2;
        ctx.stroke();
      }
    }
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
    for (const tile of this.vm.tiles) {
      out.push({ id: tile.id, x: tile.x, y: tile.y, w: tile.w, h: tile.h });
    }
    return out;
  }

  private drawStaticTile(
    ctx: CanvasRenderingContext2D, tile: TreemapTile, rect: TileRect, dark: boolean
  ): void {
    if (rect.w < 3 || rect.h < 3) {
      return;
    }
    const matched: boolean = this.matchesFilter(tile);
    ctx.save();
    ctx.globalAlpha = matched ? 1 : 0.24;
    if (tile.subdivided) {
      this.drawGroup(ctx, tile, rect, dark);
    } else {
      this.drawLeaf(ctx, tile, rect, dark);
    }
    ctx.restore();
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

    const fontSize: number = tile.depth === 0 ? AppText.caption : AppText.micro;
    ctx.textBaseline = 'middle';

    // 标题带右侧体积（宽敞时显示，类似 disktree，信息密度与高级感显著提升）。
    const metricText: string = this.vm.metric === 0
      ? formatSize(tile.bytes)
      : `${tile.files} 项`;
    ctx.font = `${AppText.micro}px sans-serif`;
    const metricWidth: number = ctx.measureText(metricText).width;
    const showMetric: boolean = tile.hw >= metricWidth + 68;
    if (showMetric) {
      ctx.fillStyle = dark ? 'rgba(148, 163, 184, 0.85)' : 'rgba(71, 85, 105, 0.72)';
      ctx.fillText(metricText, tile.hx + tile.hw - metricWidth - 7, dotY);
    }

    const nameMaxW: number = showMetric
      ? Math.max(12, tile.hw - metricWidth - 30)
      : Math.max(12, tile.hw - 22);
    ctx.font = `${fontSize}px sans-serif`;
    ctx.fillStyle = dark ? TreemapPalette.textOnTileDark : TreemapPalette.textOnTileLight;
    ctx.fillText(this.fitText(ctx, tile.name, nameMaxW), tile.hx + 16, dotY);
  }

  /** 所有叶子块 100% 统一圆角（小方块按 w/2, h/2 自适应圆角，无直角割裂感）。 */
  private drawLeaf(
    ctx: CanvasRenderingContext2D, tile: TreemapTile, rect: TileRect, dark: boolean
  ): void {
    const steps: string[] = TreemapPalette.steps(tile.isOthers ? 0 : tile.kind, dark);
    this.roundRectPath(ctx, rect.x, rect.y, rect.w, rect.h, LEAF_RADIUS);

    if (tile.isOthers) {
      ctx.fillStyle = dark ? 'rgba(148, 163, 184, 0.20)' : 'rgba(148, 163, 184, 0.24)';
    } else if (rect.w < 16 || rect.h < 16) {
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

    const inset: number = Math.min(LEAF_RADIUS, Math.max(0, rect.w / 2 - 1),
      Math.max(0, rect.h / 2 - 1));
    if (inset >= 1.5 && rect.w > inset * 2 + 4 && rect.h >= 16) {
      ctx.beginPath();
      ctx.moveTo(rect.x + inset, rect.y + 0.5);
      ctx.lineTo(rect.x + rect.w - inset, rect.y + 0.5);
      ctx.strokeStyle = dark ? 'rgba(255, 255, 255, 0.14)' : 'rgba(255, 255, 255, 0.78)';
      ctx.lineWidth = 1;
      ctx.stroke();
    }

    if (rect.w >= 58 && rect.h >= 28) {
      const textColor: string = dark ? TreemapPalette.textOnTileDark : TreemapPalette.textOnTileLight;
      ctx.fillStyle = textColor;
      ctx.textBaseline = 'top';
      ctx.font = `${AppText.caption}px sans-serif`;
      ctx.fillText(this.fitText(ctx, tile.name, rect.w - 14), rect.x + 7, rect.y + 7);
      if (rect.h >= 48) {
        ctx.font = `${AppText.micro}px sans-serif`;
        ctx.fillStyle = dark ? 'rgba(226, 232, 240, 0.70)' : 'rgba(51, 65, 85, 0.75)';
        const detail: string = this.vm.metric === 0
          ? formatSize(tile.bytes)
          : `${tile.files} 项`;
        ctx.fillText(this.fitText(ctx, detail, rect.w - 14), rect.x + 7,
          rect.y + 7 + AppText.caption + 4);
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

  private fitText(ctx: CanvasRenderingContext2D, text: string, maxWidth: number): string {
    if (maxWidth <= 0 || text.length === 0) {
      return '';
    }
    if (ctx.measureText(text).width <= maxWidth) {
      return text;
    }
    let lo: number = 1;
    let hi: number = text.length;
    while (lo < hi) {
      const mid: number = (lo + hi + 1) >> 1;
      if (ctx.measureText(text.substring(0, mid) + '…').width <= maxWidth) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return text.substring(0, lo) + '…';
  }

  /* ---------------- 零拷贝命中测试与悬浮提示卡 ---------------- */

  private hitTileDirect(bx: number, by: number): TreemapTile | null {
    const tiles: TreemapTile[] = this.vm.tiles;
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

  private findDeepestDirDirect(bx: number, by: number): TreemapTile | null {
    const tiles: TreemapTile[] = this.vm.tiles;
    for (let i: number = tiles.length - 1; i >= 0; i--) {
      const tile: TreemapTile = tiles[i];
      if (!tile.isDir || tile.isOthers) {
        continue;
      }
      if (bx >= tile.x && bx < tile.x + tile.w && by >= tile.y && by < tile.y + tile.h) {
        return tile;
      }
    }
    return null;
  }

  private tileAt(x: number, y: number): TreemapTile | null {
    const base: ViewPoint = screenToBase(this.animator.renderView(Date.now()), x, y);
    return this.hitTileDirect(base.x, base.y);
  }

  private isInTopChildren(id: string): boolean {
    for (const item of this.vm.topChildren) {
      if (item.path === id) {
        return true;
      }
    }
    return false;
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
    const hit: TreemapTile | null = this.tileAt(x, y);
    this.updateTooltip(hit, x, y);
    const nextId: string = hit === null ? '' : hit.id;
    if (nextId === this.localHoveredId) {
      return;
    }
    const prevWasTop: boolean = this.localHoveredId.length > 0 && this.isInTopChildren(this.localHoveredId);
    const nextIsTop: boolean = nextId.length > 0 && this.isInTopChildren(nextId);
    this.localHoveredId = nextId;
    if (prevWasTop || nextIsTop) {
      this.vm.onHover(nextIsTop ? nextId : '');
    }
    this.animator.targetGlow = hit === null ? 0 : 1;
    this.ensureFrames();
  }

  private handleAxis(event: AxisEvent): void {
    if (event.action === AxisAction.NONE || event.action === AxisAction.END || this.animator.animating) {
      return;
    }
    const steps: number = normalizeWheelSteps(event.getVerticalAxisValue(), event.scrollStep ?? 0);
    if (steps === 0) {
      return;
    }
    this.tipVisible = false;
    const width: number = this.vm.viewportWidth;
    const height: number = this.vm.viewportHeight;
    const target: ViewTransform = this.animator.applyWheel(event.x, event.y, steps, width, height);
    this.ensureFrames();

    const base: ViewPoint = screenToBase(target, event.x, event.y);
    const dir: TreemapTile | null = this.findDeepestDirDirect(base.x, base.y);
    const canDrill: boolean = dir !== null
      && dir.path.length > 0
      && dir.path !== this.vm.currentRootPath;
    const now: number = Date.now();
    const cooling: boolean = now - this.animator.lastDrillAt < TREEMAP_DRILL_COOLDOWN_MS;

    if (steps < 0 && shouldDrillThrough(target.scale, canDrill, cooling)) {
      this.animator.lastDrillAt = now;
      if (dir !== null) {
        this.vm.onSelect(dir);
        this.vm.setRootPath(dir.path, TREEMAP_ANIM_ZOOM_IN);
      }
      return;
    }
    if (steps > 0) {
      this.animator.downSteps += steps;
      if (shouldStepBack(target.scale, this.animator.downSteps, cooling)) {
        const parent: string = parentPathOf(this.vm.currentRootPath, this.indexedRoots);
        this.animator.lastDrillAt = now;
        this.animator.downSteps = 0;
        this.vm.setRootPath(parent, TREEMAP_ANIM_ZOOM_OUT);
      }
    } else if (steps < 0) {
      this.animator.downSteps = 0;
    }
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
    .borderRadius(AppRadius.card)
    .clip(true)
    .linearGradient({
      angle: 145,
      colors: [
        [AppColor.pageAlt, 0.0],
        [AppColor.surface, 0.55],
        [AppColor.pageAlt, 1.0],
      ]
    })
    .onAreaChange((_oldVal: Area, newVal: Area) => {
      this.vm.onViewportChanged(Number(newVal.width), Number(newVal.height));
    })
    .onHover((isHover: boolean) => {
      if (!isHover) {
        this.tipVisible = false;
        if (this.localHoveredId.length > 0 && this.isInTopChildren(this.localHoveredId)) {
          this.vm.onHover('');
        }
        this.localHoveredId = '';
        this.animator.targetGlow = 0;
        this.ensureFrames();
      }
    })
    .onMouse((event: MouseEvent) => {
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
