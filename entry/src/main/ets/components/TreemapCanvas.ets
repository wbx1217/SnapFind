import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { TreemapTile } from 'libfilesearch.so';
import {
  TREEMAP_ANIM_MORPH, TREEMAP_ANIM_NONE, TREEMAP_ANIM_ZOOM_IN, TREEMAP_ANIM_ZOOM_OUT,
  TREEMAP_DRILL_COOLDOWN_MS
} from '../common/constants/AppConfig';
import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { TreemapPalette } from '../common/theme/TreemapPalette';
import { formatSize } from '../common/util/FormatUtils';
import { FileActionService } from '../data/service/FileActionService';
import {
  findDeepestDirTile, hitTestTile, normalizeWheelSteps, parentPathOf, screenToBase,
  shouldDrillThrough, shouldStepBack, tileMatchesQuery, TileRect, TreemapTileView, ViewPoint,
  ViewTransform
} from '../domain/TreemapViewport';
import { TreemapViewModel } from '../viewmodel/TreemapViewModel';
import { AnimTile, TreemapAnimator } from './TreemapAnimator';
import { ResultContextMenu } from './ResultContextMenu';

const DOUBLE_CLICK_MS: number = 320;
const TILE_RADIUS: number = 8;
const GROUP_RADIUS: number = 12;
const FRAME_MS: number = 16;

/**
 * 空间分布画布（M4：分层静态材质 + 三组动效 + 滚轮穿层 + 右键复用）。
 *
 * 帧循环只在动画/相机/聚光未收敛时存在，静止时 clearInterval，零空转。
 * 所有几何计算在 domain 层，文件动作在 data/service 层，本组件只负责绘制与事件路由。
 */
@ComponentV2
export struct TreemapCanvas {
  @Require @Param vm: TreemapViewModel;
  // V2 的 @Monitor 只能观察组件自身的状态变量：VM 的令牌必须在父组件里拆成 @Param 传进来，
  // 直接写 @Monitor('vm.animationToken') 或监控不存在的字段都会静默失效。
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
  private context: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.settings);
  private animator: TreemapAnimator = new TreemapAnimator();
  private frameTimer: number = -1;
  private mouseBase: ViewPoint = { x: 0, y: 0 };
  private lastClickAt: number = 0;
  private lastClickId: string = '';
  /** 右键菜单的 builder 必须能观察到这里：V2 下 private 字段变化不会重建 @Builder。 */
  @Local menuTarget: TreemapTile | null = null;

  aboutToDisappear(): void {
    this.stopFrames();
  }

  /* ---------------- 帧循环 ---------------- */

  private ensureFrames(): void {
    if (this.frameTimer >= 0) {
      return;
    }
    this.frameTimer = setInterval(() => this.onFrame(), FRAME_MS) as number;
  }

  private stopFrames(): void {
    if (this.frameTimer >= 0) {
      clearInterval(this.frameTimer);
      this.frameTimer = -1;
    }
  }

  private onFrame(): void {
    const wasAnimating: boolean = this.animator.animating;
    const busy: boolean = this.animator.tick(Date.now());
    if (wasAnimating && !this.animator.animating) {
      this.animator.commitRects(this.asAnimTiles());
    }
    this.vm.onZoomChanged(this.animator.view.scale);
    this.render();
    if (!busy) {
      this.stopFrames();
    }
  }

  /* ---------------- ViewModel 观察 ---------------- */

  @Monitor('paintToken')
  onPaintChanged(_monitor: IMonitor): void {
    this.render();
  }

  @Monitor('animationToken')
  onAnimationChanged(_monitor: IMonitor): void {
    const kind: number = this.animationKind;
    if (kind === TREEMAP_ANIM_NONE) {
      return;
    }
    if (kind === TREEMAP_ANIM_ZOOM_IN || kind === TREEMAP_ANIM_ZOOM_OUT) {
      this.animator.beginZoom(kind, this.drillSourceRect,
        this.vm.viewportWidth, this.vm.viewportHeight);
      this.vm.onZoomChanged(1);
    } else {
      this.animator.beginMorph(this.asAnimTiles());
    }
    this.animator.commitRects(this.asAnimTiles());
    this.ensureFrames();
    this.render();
  }

  @Monitor('zoomResetToken')
  onZoomReset(_monitor: IMonitor): void {
    this.animator.resetCamera();
    this.vm.onZoomChanged(1);
    this.render();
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

  /* ---------------- 绘制 ---------------- */

  private isDark(): boolean {
    try {
      const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      return context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    } catch (_err) {
      return false;
    }
  }

  /** Canvas 直接用 vp 逻辑坐标绘制，不叠加物理像素缩放矩阵。 */
  private render(): void {
    const width: number = this.vm.viewportWidth;
    const height: number = this.vm.viewportHeight;
    const ctx: CanvasRenderingContext2D = this.context;
    if (width <= 0 || height <= 0 || !Number.isFinite(width) || !Number.isFinite(height)) {
      return;
    }
    if (ctx.width <= 0 || ctx.height <= 0) {
      return;
    }
    ctx.setTransform(1, 0, 0, 1, 0, 0);
    ctx.clearRect(0, 0, width, height);
    const dark: boolean = this.isDark();
    ctx.fillStyle = dark ? TreemapPalette.canvasDark : TreemapPalette.canvasLight;
    ctx.fillRect(0, 0, width, height);
    this.drawAmbientGlow(ctx, width, height, dark);

    const now: number = Date.now();
    const view: ViewTransform = this.animator.renderView(now);
    ctx.save();
    ctx.scale(view.scale, view.scale);
    ctx.translate(-view.ox, -view.oy);
    // 扫光跟随的是鼠标的屏幕位置，换算到 base 坐标后才能画进瓦片内部。
    this.mouseBase = screenToBase(view, this.animator.sweepX, this.animator.sweepY);
    for (const tile of this.vm.tiles) {
      const override: TileRect | null = this.animator.rectFor(tile.id, now);
      const rect: TileRect = override === null
        ? { x: tile.x, y: tile.y, w: tile.w, h: tile.h }
        : override;
      this.drawTile(ctx, tile, rect, dark);
    }
    ctx.restore();
  }

  private drawAmbientGlow(
    ctx: CanvasRenderingContext2D, width: number, height: number, dark: boolean
  ): void {
    const radius: number = Math.max(width, height) * 0.72;
    const cool = ctx.createRadialGradient(width * 0.18, height * 0.08, 0,
      width * 0.18, height * 0.08, radius);
    cool.addColorStop(0, TreemapPalette.rgba(TreemapPalette.glowCool, dark ? 0.13 : 0.20));
    cool.addColorStop(1, TreemapPalette.rgba(TreemapPalette.glowCool, 0));
    ctx.fillStyle = cool;
    ctx.fillRect(0, 0, width, height);

    const warm = ctx.createRadialGradient(width * 0.86, height * 0.94, 0,
      width * 0.86, height * 0.94, radius * 0.8);
    warm.addColorStop(0, TreemapPalette.rgba(TreemapPalette.glowWarm, dark ? 0.10 : 0.14));
    warm.addColorStop(1, TreemapPalette.rgba(TreemapPalette.glowWarm, 0));
    ctx.fillStyle = warm;
    ctx.fillRect(0, 0, width, height);
  }

  /** ArkTS 禁止两个命名接口之间的结构化赋值，显式转成领域层视图类型。 */
  private asView(tile: TreemapTile): TreemapTileView {
    const view: TreemapTileView = {
      id: tile.id,
      name: tile.name,
      path: tile.path,
      parentPath: tile.parentPath,
      isDir: tile.isDir,
      isOthers: tile.isOthers,
      othersCount: tile.othersCount,
      kind: tile.kind,
      bytes: tile.bytes,
      files: tile.files,
      depth: tile.depth,
      subdivided: tile.subdivided,
      x: tile.x,
      y: tile.y,
      w: tile.w,
      h: tile.h,
      hasHeader: tile.hasHeader,
      hx: tile.hx,
      hy: tile.hy,
      hw: tile.hw,
      hh: tile.hh
    };
    return view;
  }

  private asViews(): TreemapTileView[] {
    const out: TreemapTileView[] = [];
    for (const tile of this.vm.tiles) {
      out.push(this.asView(tile));
    }
    return out;
  }

  /** ArkTS 不做命名接口间的结构化赋值，给动画器一份显式的最小载荷。 */
  private asAnimTiles(): AnimTile[] {
    const out: AnimTile[] = [];
    for (const tile of this.vm.tiles) {
      out.push({ id: tile.id, x: tile.x, y: tile.y, w: tile.w, h: tile.h });
    }
    return out;
  }

  private drawTile(
    ctx: CanvasRenderingContext2D, tile: TreemapTile, rect: TileRect, dark: boolean
  ): void {
    if (rect.w < 4 || rect.h < 4) {
      return;
    }
    const matched: boolean = tileMatchesQuery(
      this.asView(tile), this.vm.queryLower, this.vm.categoryMask
    );
    const hovered: boolean = this.vm.hoveredId === tile.id;
    const glow: number = this.animator.hoverGlow;
    // 悬停聚光：非目标叶子退让 ~14%，匹配失败的基础再暗化。
    const dim: number = glow > 0.01 && !hovered && !tile.subdivided ? 0.14 * glow : 0;
    ctx.save();
    ctx.globalAlpha = matched ? 1 - dim : 0.24;
    if (tile.subdivided) {
      this.drawGroup(ctx, tile, rect, dark);
    } else {
      this.drawLeaf(ctx, tile, rect, dark, hovered && glow > 0.01);
    }
    const selected: boolean = this.vm.selectedTile !== null && this.vm.selectedTile.id === tile.id;
    if (selected || hovered) {
      this.roundRectPath(ctx, rect.x, rect.y, rect.w, rect.h,
        tile.subdivided ? GROUP_RADIUS : TILE_RADIUS);
      ctx.strokeStyle = selected ? TreemapPalette.accent : TreemapPalette.rgba('#FFFFFF', 0.9);
      ctx.lineWidth = selected ? 2 : 1.5;
      ctx.stroke();
    }
    ctx.restore();
  }

  private drawGroup(
    ctx: CanvasRenderingContext2D, tile: TreemapTile, rect: TileRect, dark: boolean
  ): void {
    this.roundRectPath(ctx, rect.x, rect.y, rect.w, rect.h, GROUP_RADIUS);
    ctx.fillStyle = dark ? 'rgba(148, 163, 184, 0.10)' : 'rgba(255, 255, 255, 0.58)';
    ctx.fill();
    ctx.strokeStyle = dark ? 'rgba(255, 255, 255, 0.10)' : 'rgba(255, 255, 255, 0.92)';
    ctx.lineWidth = 1;
    ctx.stroke();
    if (!tile.hasHeader) {
      return;
    }
    // 形变期间标题带仍用原生矩形：父目录标题在动画中保持可读，不跟着插值抖动。
    const dotY: number = tile.hy + tile.hh / 2;
    ctx.fillStyle = TreemapPalette.rgba(TreemapPalette.base(tile.kind), 0.95);
    ctx.beginPath();
    ctx.arc(tile.hx + 6, dotY, 3, 0, Math.PI * 2);
    ctx.fill();
    ctx.fillStyle = dark ? TreemapPalette.textOnTileDark : TreemapPalette.textOnTileLight;
    ctx.font = `${AppText.caption}px sans-serif`;
    ctx.textBaseline = 'middle';
    const label: string = this.fitText(ctx, tile.name, Math.max(12, tile.hw - 22));
    ctx.fillText(label, tile.hx + 14, dotY);
  }

  private drawLeaf(
    ctx: CanvasRenderingContext2D, tile: TreemapTile, rect: TileRect,
    dark: boolean, spotlight: boolean
  ): void {
    const steps: string[] = TreemapPalette.steps(tile.isOthers ? 0 : tile.kind, dark);
    const gradient = ctx.createLinearGradient(rect.x, rect.y, rect.x + rect.w, rect.y + rect.h);
    gradient.addColorStop(0, steps[0]);
    gradient.addColorStop(0.55, steps[1]);
    gradient.addColorStop(1, steps[2]);
    this.roundRectPath(ctx, rect.x, rect.y, rect.w, rect.h, TILE_RADIUS);
    ctx.fillStyle = tile.isOthers
      ? (dark ? 'rgba(148, 163, 184, 0.22)' : 'rgba(148, 163, 184, 0.28)')
      : gradient;
    ctx.fill();

    const cushion = ctx.createRadialGradient(
      rect.x + rect.w * 0.38, rect.y + rect.h * 0.18, 0,
      rect.x + rect.w * 0.5, rect.y + rect.h * 0.5, Math.max(rect.w, rect.h) * 0.8
    );
    cushion.addColorStop(0, 'rgba(255, 255, 255, 0.30)');
    cushion.addColorStop(1, 'rgba(255, 255, 255, 0)');
    ctx.fillStyle = cushion;
    ctx.fill();

    // 小瓦片的边线必须从内缩后的线段画起：否则起点越过终点，会出现反向斜线或溢出圆角。
    const inset: number = Math.min(TILE_RADIUS, Math.max(0, rect.w / 2 - 1),
      Math.max(0, rect.h / 2 - 1));
    if (inset >= 1 && rect.w > inset * 2 + 2) {
      ctx.beginPath();
      ctx.moveTo(rect.x + inset, rect.y + 0.5);
      ctx.lineTo(rect.x + rect.w - inset, rect.y + 0.5);
      ctx.strokeStyle = 'rgba(255, 255, 255, 0.62)';
      ctx.lineWidth = 1;
      ctx.stroke();
      ctx.beginPath();
      ctx.moveTo(rect.x + inset, rect.y + rect.h - 0.5);
      ctx.lineTo(rect.x + rect.w - inset, rect.y + rect.h - 0.5);
      ctx.strokeStyle = 'rgba(15, 23, 42, 0.14)';
      ctx.stroke();
    }

    if (spotlight) {
      this.drawSpotlight(ctx, rect);
    }

    if (rect.w >= 64 && rect.h >= 30) {
      const textColor: string = dark ? TreemapPalette.textOnTileDark : TreemapPalette.textOnTileLight;
      ctx.fillStyle = textColor;
      ctx.textBaseline = 'top';
      ctx.font = `${AppText.body}px sans-serif`;
      ctx.fillText(this.fitText(ctx, tile.name, rect.w - 16), rect.x + 8, rect.y + 8);
      if (rect.h >= 54) {
        ctx.font = `${AppText.micro}px sans-serif`;
        const detail: string = `${formatSize(tile.bytes)} · ${tile.files} 项`;
        ctx.fillText(this.fitText(ctx, detail, rect.w - 16), rect.x + 8,
          rect.y + 8 + AppText.body + 3);
      }
    }
  }

  /** 鼠标跟随的径向聚光 + 斜向玻璃扫光，clip 在瓦片圆角内。 */
  private drawSpotlight(ctx: CanvasRenderingContext2D, rect: TileRect): void {
    const glow: number = this.animator.hoverGlow;
    const mx: number = this.mouseBase.x;
    const my: number = this.mouseBase.y;
    ctx.save();
    this.roundRectPath(ctx, rect.x, rect.y, rect.w, rect.h, TILE_RADIUS);
    ctx.clip();
    const radial = ctx.createRadialGradient(mx, my, 0, mx, my,
      Math.max(rect.w, rect.h) * 0.9);
    radial.addColorStop(0, `rgba(255, 255, 255, ${(0.34 * glow).toFixed(3)})`);
    radial.addColorStop(1, 'rgba(255, 255, 255, 0)');
    ctx.fillStyle = radial;
    ctx.fillRect(rect.x, rect.y, rect.w, rect.h);
    const sweep = ctx.createLinearGradient(mx - rect.w * 0.45, rect.y,
      mx + rect.w * 0.45, rect.y + rect.h);
    sweep.addColorStop(0, 'rgba(255, 255, 255, 0)');
    sweep.addColorStop(0.5, `rgba(255, 255, 255, ${(0.18 * glow).toFixed(3)})`);
    sweep.addColorStop(1, 'rgba(255, 255, 255, 0)');
    ctx.fillStyle = sweep;
    ctx.fillRect(rect.x, rect.y, rect.w, rect.h);
    ctx.restore();
  }

  private roundRectPath(
    ctx: CanvasRenderingContext2D, x: number, y: number, w: number, h: number, radius: number
  ): void {
    const r: number = Math.max(0, Math.min(radius, Math.min(w, h) / 2));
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
    if (maxWidth <= 0) {
      return '';
    }
    if (ctx.measureText(text).width <= maxWidth) {
      return text;
    }
    let out: string = text;
    while (out.length > 1 && ctx.measureText(out + '…').width > maxWidth) {
      out = out.substring(0, out.length - 1);
    }
    return out + '…';
  }

  /* ---------------- 交互 ---------------- */

  private tileAt(x: number, y: number): TreemapTile | null {
    const base = screenToBase(this.animator.renderView(Date.now()), x, y);
    const hit: TreemapTileView | null = hitTestTile(this.asViews(), base.x, base.y);
    if (hit === null) {
      return null;
    }
    for (const tile of this.vm.tiles) {
      if (tile.id === hit.id) {
        return tile;
      }
    }
    return null;
  }

  private hoverAt(x: number, y: number): void {
    this.animator.mouseX = x;
    this.animator.mouseY = y;
    const hit: TreemapTile | null = this.tileAt(x, y);
    this.vm.onHover(hit === null ? '' : hit.id);
    this.animator.targetGlow = hit === null ? 0 : 1;
    this.ensureFrames();
  }

  /** 滚轮：光标中心连续缩放，越阈值穿层，归位后继续下滚退回父目录。 */
  private handleAxis(event: AxisEvent): void {
    if (event.action === AxisAction.NONE || this.animator.animating) {
      return;
    }
    const steps: number = normalizeWheelSteps(event.getVerticalAxisValue(), event.scrollStep ?? 0);
    if (steps === 0) {
      return;
    }
    const width: number = this.vm.viewportWidth;
    const height: number = this.vm.viewportHeight;
    const target: ViewTransform = this.animator.applyWheel(event.x, event.y, steps, width, height);
    this.hoverAt(event.x, event.y);

    const base = screenToBase(target, event.x, event.y);
    const dir: TreemapTileView | null = findDeepestDirTile(this.asViews(), base.x, base.y);
    const canDrill: boolean = dir !== null
      && dir.path.length > 0
      && dir.path !== this.vm.currentRootPath;
    const now: number = Date.now();
    const cooling: boolean = now - this.animator.lastDrillAt < TREEMAP_DRILL_COOLDOWN_MS;

    if (steps < 0 && shouldDrillThrough(target.scale, canDrill, cooling)) {
      this.animator.lastDrillAt = now;
      if (dir !== null) {
        // 先选中目标，让 VM 在换布局前留下正确的下钻起始矩形。
        const source: TreemapTile | null = this.tileById(dir.id);
        this.vm.onSelect(source);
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

  private tileById(id: string): TreemapTile | null {
    for (const tile of this.vm.tiles) {
      if (tile.id === id) {
        return tile;
      }
    }
    return null;
  }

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
    Stack() {
      Canvas(this.context)
        .width('100%')
        .height('100%')
        .borderRadius(AppRadius.card)
        .clip(true)
        .onReady(() => {
          this.render();
        })
        .onAreaChange((_oldVal: Area, newVal: Area) => {
          this.vm.onViewportChanged(Number(newVal.width), Number(newVal.height));
        })
        .onHover((isHover: boolean) => {
          if (!isHover) {
            this.vm.onHover('');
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
            // 双击必须落在同一块上：连点两个不同瓦片不应误触发打开。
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
    .width('100%')
    .height('100%')
    .backgroundColor(AppColor.pageAlt)
    .borderRadius(AppRadius.card)
  }
}
