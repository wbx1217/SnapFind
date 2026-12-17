import {
  TREEMAP_ANIM_MORPH, TREEMAP_ANIM_ZOOM_OUT, TREEMAP_MAX_SCALE
} from '../common/constants/AppConfig';
import {
  CameraPair, clampCameraForViewport, easeInOutCubic, easeOutCubic, lerpRect, lerpView, TileRect,
  ViewTransform, zoomAt
} from '../domain/TreemapViewport';

/** 动画需要的瓦片最小载荷；组件传 TreemapTile[] 即可（结构化兼容）。 */
export interface AnimTile {
  id: string;
  x: number;
  y: number;
  w: number;
  h: number;
}

interface CanvasAnimation {
  kind: number;
  startedAt: number;
  duration: number;
  startView: ViewTransform;
  endView: ViewTransform;
  fromRects: Map<string, TileRect>;
  toRects: Map<string, TileRect>;
}

const ZOOM_DURATION_MS: number = 220;
const MORPH_DURATION_MS: number = 180;
const IDENTITY: ViewTransform = { scale: 1, ox: 0, oy: 0 };

function copyView(v: ViewTransform): ViewTransform {
  return { scale: v.scale, ox: v.ox, oy: v.oy };
}

function collectRects(tiles: AnimTile[]): Map<string, TileRect> {
  const out: Map<string, TileRect> = new Map<string, TileRect>();
  for (const tile of tiles) {
    out.set(tile.id, { x: tile.x, y: tile.y, w: tile.w, h: tile.h });
  }
  return out;
}

function progress(anim: CanvasAnimation, now: number): number {
  const raw: number = (now - anim.startedAt) / anim.duration;
  return Number.isFinite(raw) ? Math.max(0, Math.min(1, raw)) : 1;
}

/**
 * 空间分布画布的动画状态机（渲染层，纯 TS）。
 *
 * 只保存「当前画到哪」和「下一帧要到哪」，不持有 UIContext、不画任何东西。
 * 帧循环由 Canvas 组件驱动：tick() 返回 false 时组件必须停掉定时器，
 * 这是「静止零帧刷新」的唯一判据。
 */
export class TreemapAnimator {
  /** 交互相机：滚轮后逐帧向 targetView 逼近。 */
  view: ViewTransform = copyView(IDENTITY);
  targetView: ViewTransform = copyView(IDENTITY);
  /** 悬停聚光强度，0 → 1 平滑过渡。 */
  hoverGlow: number = 0;
  targetGlow: number = 0;
  /** 鼠标在画布 vp 坐标中的位置；扫光平滑跟随。 */
  mouseX: number = 0;
  mouseY: number = 0;
  sweepX: number = 0;
  sweepY: number = 0;
  /** 归位后继续下滚的累计格数，用于自动退回父目录。 */
  downSteps: number = 0;
  lastDrillAt: number = 0;

  private anim: CanvasAnimation | null = null;
  private rects: Map<string, TileRect> = new Map<string, TileRect>();

  get animating(): boolean {
    return this.anim !== null;
  }

  /** 当前是否处于形变（morph）动画：此期间命中矩形是插值旧布局，画布应禁用命中测试（P3-12）。 */
  get morphing(): boolean {
    return this.anim !== null && this.anim.kind === TREEMAP_ANIM_MORPH;
  }

  /** 推进一帧；返回 true 表示还需要下一帧。 */
  tick(now: number): boolean {
    let busy: boolean = false;
    if (this.anim !== null) {
      if (progress(this.anim, now) >= 1) {
        this.view = copyView(this.anim.endView);
        this.targetView = copyView(this.anim.endView);
        this.anim = null;
      } else {
        busy = true;
      }
    } else if (this.cameraMoving()) {
      this.view = lerpView(this.view, this.targetView, 0.48);
      if (!this.cameraMoving()) {
        this.view = copyView(this.targetView);
      }
      busy = true;
    }
    if (Math.abs(this.targetGlow - this.hoverGlow) > 0.015) {
      this.hoverGlow += (this.targetGlow - this.hoverGlow) * 0.42;
      busy = true;
    } else {
      this.hoverGlow = this.targetGlow;
    }
    this.sweepX = this.mouseX;
    this.sweepY = this.mouseY;
    return busy;
  }

  private cameraMoving(): boolean {
    return Math.abs(this.view.scale - this.targetView.scale) > 0.0005
      || Math.abs(this.view.ox - this.targetView.ox) > 0.05
      || Math.abs(this.view.oy - this.targetView.oy) > 0.05;
  }

  /** 当前帧真正用于绘制的相机：动画期间取插值，静止时就是交互相机。 */
  renderView(now: number): ViewTransform {
    if (this.anim === null) {
      return copyView(this.view);
    }
    const t: number = progress(this.anim, now);
    const eased: number = this.anim.kind === TREEMAP_ANIM_MORPH
      ? easeInOutCubic(t)
      : easeOutCubic(t);
    return lerpView(this.anim.startView, this.anim.endView, eased);
  }

  /** 形变动画期间按 id 给出插值矩形；非形变返回 null，绘制时回落到瓦片自身矩形。 */
  rectFor(id: string, now: number): TileRect | null {
    if (this.anim === null || this.anim.kind !== TREEMAP_ANIM_MORPH) {
      return null;
    }
    const to: TileRect | undefined = this.anim.toRects.get(id);
    if (to === undefined) {
      return null;
    }
    const from: TileRect | undefined = this.anim.fromRects.get(id);
    if (from === undefined) {
      return to;
    }
    return lerpRect(from, to, easeInOutCubic(progress(this.anim, now)));
  }

  /** 下钻 / 返回缩放：250ms easeOutCubic。sourceRect 是旧瓦片在屏幕上的矩形。 */
  beginZoom(kind: number, sourceRect: TileRect | null, width: number, height: number): void {
    let start: ViewTransform = copyView(IDENTITY);
    if (kind === TREEMAP_ANIM_MORPH) {
      return;
    }
    if (kind === TREEMAP_ANIM_ZOOM_OUT) {
      // 返回上一层：从略微放大的居中态柔和缩回 1.0× 全览，结束帧零跳变。
      let zoom: number = 1.38;
      if (sourceRect !== null && sourceRect.w > 1 && sourceRect.h > 1) {
        const raw: number = Math.min(width / (sourceRect.w * 1.15), height / (sourceRect.h * 1.15));
        zoom = Number.isFinite(raw) ? Math.max(1.22, Math.min(1.65, raw)) : 1.38;
      }
      start = {
        scale: zoom,
        ox: (width - width / zoom) / 2,
        oy: (height - height / zoom) / 2
      };
    } else if (sourceRect !== null) {
      // 下钻进场：从目标目录所在方位（如右下角）平滑放大铺满到全览（往左上角展开）。
      const safeW: number = Math.max(1, width);
      const safeH: number = Math.max(1, height);
      const rawScale: number = Math.min(sourceRect.w / safeW, sourceRect.h / safeH);
      const scale: number = Number.isFinite(rawScale)
        ? Math.max(0.32, Math.min(0.76, rawScale))
        : 0.55;
      // 保持目标目录中心与缩放后的视口中心对齐，方向感清晰自然（右下 -> 左上，左上 -> 右下）。
      const cx: number = sourceRect.x + sourceRect.w / 2;
      const cy: number = sourceRect.y + sourceRect.h / 2;
      const targetLeft: number = Math.max(0, Math.min(safeW * (1 - scale), cx - (safeW * scale) / 2));
      const targetTop: number = Math.max(0, Math.min(safeH * (1 - scale), cy - (safeH * scale) / 2));
      start = { scale: scale, ox: -targetLeft / scale, oy: -targetTop / scale };
    }
    this.anim = {
      kind: kind,
      startedAt: Date.now(),
      duration: ZOOM_DURATION_MS,
      startView: start,
      endView: copyView(IDENTITY),
      fromRects: new Map<string, TileRect>(),
      toRects: new Map<string, TileRect>()
    };
    this.view = copyView(start);
    this.targetView = copyView(IDENTITY);
    this.downSteps = 0;
  }

  /** 指标 / 深度切换形变：按 id 匹配旧矩形与新矩形，280ms easeInOutCubic。 */
  beginMorph(tiles: AnimTile[]): void {
    const to: Map<string, TileRect> = collectRects(tiles);
    const from: Map<string, TileRect> = this.rects.size > 0 ? this.rects : to;
    this.anim = {
      kind: TREEMAP_ANIM_MORPH,
      startedAt: Date.now(),
      duration: MORPH_DURATION_MS,
      startView: copyView(this.view),
      endView: copyView(this.view),
      fromRects: from,
      toRects: to
    };
  }

  /** 动画结束或静态重绘后更新布局快照，供下一次形变使用。 */
  commitRects(tiles: AnimTile[]): void {
    this.rects = collectRects(tiles);
  }

  /** 滚轮：以光标为不动点更新目标相机，单格约 1.22×（3 格左右达 1.75× 穿层）。 */
  applyWheel(x: number, y: number, steps: number, width: number, height: number): ViewTransform {
    const factor: number = Math.pow(1.22, -steps);
    this.targetView = zoomAt(this.targetView, x, y, factor, width, height, TREEMAP_MAX_SCALE);
    return this.targetView;
  }

  /** 0 / Esc / 重置胶囊：立刻归位并丢弃进行中的动画。 */
  resetCamera(): void {
    this.anim = null;
    this.view = copyView(IDENTITY);
    this.targetView = copyView(IDENTITY);
    this.downSteps = 0;
    this.mouseX = 0;
    this.mouseY = 0;
    this.sweepX = 0;
    this.sweepY = 0;
  }

  /**
   * 视口尺寸变化（拖窗口 / 收起分栏，P2-24）：
   * - 丢弃按旧视口尺寸计算的进行中动画（其起止相机已不适用）；
   * - 当前相机与目标相机成对按新视口夹紧，旧 origin 越界时自动收回，避免裁剪跳过全部瓦片导致白屏；
   * - 返回夹紧后的当前相机，供画布回写 zoomScale 并让 bakedView 失效后重画。
   */
  onViewportChanged(width: number, height: number, maxScale: number): ViewTransform {
    if (!Number.isFinite(width) || !Number.isFinite(height) || width <= 0 || height <= 0) {
      return copyView(this.view);
    }
    this.anim = null;
    const pair: CameraPair = clampCameraForViewport(this.view, this.targetView, width, height, maxScale);
    this.view = copyView(pair.view);
    this.targetView = copyView(pair.target);
    this.downSteps = 0;
    return copyView(this.view);
  }
}
