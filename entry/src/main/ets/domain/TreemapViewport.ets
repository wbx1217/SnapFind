/**
 * 空间分布的纯领域逻辑：相机、命中测试、面包屑与聚光过滤。
 *
 * 这里不 import 任何 ArkUI / Kit / .so 模块，因此 tools/domain-guard 可以直接
 * 把本文件转成 TS 在 node 里跑单测。类型 `TreemapTileView` 与 N-API 的
 * `TreemapTile` 结构完全一致（TS 结构化匹配），UI 可以直接传原生结果进来。
 *
 * 坐标约定：
 * - `base` = Rust 返回的未缩放布局坐标（逻辑像素）
 * - `screen` = 画布上的可见坐标
 * - 恒等式：screen = (base - origin) * scale，其中 origin = (ox, oy)
 */

import { KIND_ALL } from '../common/constants/SearchKinds';

/** 与 libfilesearch.so 的 TreemapTile 同构，可互相赋值。 */
export interface TreemapTileView {
  id: string;
  name: string;
  path: string;
  parentPath: string;
  isDir: boolean;
  isOthers: boolean;
  othersCount: number;
  kind: number;
  bytes: string;
  files: number;
  depth: number;
  subdivided: boolean;
  x: number;
  y: number;
  w: number;
  h: number;
  hasHeader: boolean;
  hx: number;
  hy: number;
  hw: number;
  hh: number;
}

/** 连续缩放相机。ox/oy 是 base 坐标系里落到屏幕 (0,0) 的点。 */
export interface ViewTransform {
  scale: number;
  ox: number;
  oy: number;
}

export interface ViewPoint {
  x: number;
  y: number;
}

/** 一组关联相机（当前帧相机 + 交互目标相机），供视口变化时成对夹紧。 */
export interface CameraPair {
  view: ViewTransform;
  target: ViewTransform;
}

export interface Breadcrumb {
  path: string;
  name: string;
}

/** 最小矩形，供瓦片 → 相机变换与插值动画复用。 */
export interface TileRect {
  x: number;
  y: number;
  w: number;
  h: number;
}

/** 滚轮放大穿层阈值：约 3 格滚轮放大后光标下的目录自动成为新的根。 */
export const TREEMAP_DRILL_SCALE: number = 1.75;
/** 视为「已归位」的缩放上限；低于它继续下滚才计入回退。 */
export const TREEMAP_RESET_SCALE: number = 1.03;

function clampNumber(value: number, lo: number, hi: number, fallback: number): number {
  if (!Number.isFinite(value)) {
    return fallback;
  }
  const upper: number = Math.max(lo, hi);
  return Math.min(upper, Math.max(lo, value));
}

/** 把画布逻辑坐标映射回未缩放布局坐标。 */
export function screenToBase(v: ViewTransform, sx: number, sy: number): ViewPoint {
  const scale: number = clampNumber(v.scale, 1, Number.MAX_VALUE, 1);
  return { x: sx / scale + v.ox, y: sy / scale + v.oy };
}

/**
 * 约束 scale ∈ [1, maxScale]，并把 origin 夹在「可见矩形不越出布局」的范围内。
 * 返回新对象，不修改入参。
 */
export function clampView(
  v: ViewTransform, width: number, height: number, maxScale: number
): ViewTransform {
  const scale: number = clampNumber(v.scale, 1, Math.max(1, maxScale), 1);
  const maxOx: number = Math.max(0, width - width / scale);
  const maxOy: number = Math.max(0, height - height / scale);
  return {
    scale: scale,
    ox: clampNumber(v.ox, 0, maxOx, 0),
    oy: clampNumber(v.oy, 0, maxOy, 0)
  };
}

/**
 * 视口尺寸变化（拖窗口 / 收起分栏）后成对夹紧当前相机与目标相机。
 *
 * 只更新宽高、不夹紧相机时：旧视口下放大并平移过的 origin 可能超出新视口的可见范围，
 * 绘制阶段按可见矩形裁剪会跳过全部瓦片 → 整屏空白；同时 zoomScale 胶囊仍显示旧倍率。
 * 这里统一走 {@link clampView}：scale 留在 [1, maxScale]，origin 收到新视口允许的范围内，
 * 返回新对象、不修改入参，便于 domain-guard 纯函数测试。
 */
export function clampCameraForViewport(
  view: ViewTransform,
  target: ViewTransform,
  width: number,
  height: number,
  maxScale: number
): CameraPair {
  return {
    view: clampView(view, width, height, maxScale),
    target: clampView(target, width, height, maxScale)
  };
}

/**
 * 以光标为不动点缩放：缩放前后 (sx, sy) 对应的 base 点保持同一坐标。
 * 缩放后统一走 clampView，因此贴边时 origin 自然收敛到 0。
 */
export function zoomAt(
  v: ViewTransform, sx: number, sy: number, factor: number,
  width: number, height: number, maxScale: number
): ViewTransform {
  const before: ViewPoint = screenToBase(v, sx, sy);
  const rawFactor: number = Number.isFinite(factor) && factor > 0 ? factor : 1;
  const targetScale: number = clampNumber(v.scale * rawFactor, 1, Math.max(1, maxScale), v.scale);
  const next: ViewTransform = {
    scale: targetScale,
    ox: before.x - sx / targetScale,
    oy: before.y - sy / targetScale
  };
  return clampView(next, width, height, maxScale);
}

/**
 * 命中测试：倒序遍历，最后一个画出来的在最上层。
 *
 * 已细分的父目录只有标题带属于自己（body 归子节点），这样鼠标停在标题带上
 * 能选中父目录，停在子块之间的 padding 上不会误选父目录。
 */
export function hitTestTile(
  tiles: TreemapTileView[], bx: number, by: number
): TreemapTileView | null {
  for (let i: number = tiles.length - 1; i >= 0; i--) {
    const tile: TreemapTileView = tiles[i];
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

/**
 * 滚轮穿层用：倒序扫描瓦片，按**完整目录矩形**取光标下最深的可进入目录。
 *
 * 不能用 hitTestTile：已细分目录的 body 归子节点，命中测试只允许命中标题带；
 * 但滚轮下钻关心的是「光标落在哪个目录内部」，因此这里按 x/y/w/h 整块判断。
 * Rust 的瓦片按深度优先顺序输出，倒序第一个命中者即最深目录。
 */
export function findDeepestDirTile(
  tiles: TreemapTileView[], bx: number, by: number
): TreemapTileView | null {
  for (let i: number = tiles.length - 1; i >= 0; i--) {
    const tile: TreemapTileView = tiles[i];
    if (!tile.isDir || tile.isOthers) {
      continue;
    }
    if (bx >= tile.x && bx < tile.x + tile.w && by >= tile.y && by < tile.y + tile.h) {
      return tile;
    }
  }
  return null;
}

function normalizePath(path: string): string {
  let out: string = path;
  while (out.length > 1 && (out.endsWith('/') || out.endsWith('\\'))) {
    out = out.substring(0, out.length - 1);
  }
  return out;
}

interface PathParts {
  base: string;
  parts: string[];
}

function splitPath(path: string): PathParts {
  const normalized: string = normalizePath(path);
  let base: string = '';
  if (normalized.startsWith('/')) {
    base = '/';
  } else if (normalized.length >= 3 && normalized.charAt(1) === ':') {
    base = normalized.substring(0, 3); // Windows 盘符根 C:\
  }
  const body: string = normalized.substring(base.length);
  const parts: string[] = [];
  let current: string = '';
  for (let i: number = 0; i < body.length; i++) {
    const ch: string = body.charAt(i);
    if (ch === '/' || ch === '\\') {
      if (current.length > 0) {
        parts.push(current);
        current = '';
      }
    } else {
      current += ch;
    }
  }
  if (current.length > 0) {
    parts.push(current);
  }
  return { base: base, parts: parts };
}

function appendPart(base: string, acc: string, part: string): string {
  if (acc.length === 0) {
    return base.length > 0 ? base + part : part;
  }
  if (acc.endsWith('/') || acc.endsWith('\\')) {
    return acc + part;
  }
  return acc + (base === '\\' ? '\\' : '/') + part;
}

/**
 * 绝对路径 → 可点击面包屑。首项固定为「全部目录」(path = '')。
 *
 * indexedRoots 用来把长路径压成「全部目录 / Documents / 子目录」：
 * 命中最长的前缀根后，根内部的分段不再逐层显示。
 */
export function buildBreadcrumbs(rootPath: string, indexedRoots: string[]): Breadcrumb[] {
  const out: Breadcrumb[] = [{ path: '', name: '全部目录' }];
  const normalized: string = normalizePath(rootPath);
  if (normalized.length === 0) {
    return out;
  }
  const parsed: PathParts = splitPath(normalized);

  let skip: number = 0;
  let bestLen: number = -1;
  for (const raw of indexedRoots) {
    const root: string = normalizePath(raw);
    if (root.length === 0) {
      continue;
    }
    const same: boolean = root === normalized;
    const nextChar: string = normalized.charAt(root.length);
    const under: boolean = root === '/'
      ? normalized.startsWith('/')
      : normalized.startsWith(root) && (nextChar === '/' || nextChar === '\\');
    if ((same || under) && root.length > bestLen) {
      bestLen = root.length;
      skip = splitPath(root).parts.length;
    }
  }

  let acc: string = parsed.base;
  for (let i: number = 0; i < parsed.parts.length; i++) {
    acc = appendPart(parsed.base, acc, parsed.parts[i]);
    if (i < skip - 1) {
      continue;
    }
    if (i === skip - 1 && bestLen >= 0) {
      out.push({ path: normalizePath(acc), name: parsed.parts[i] });
    } else {
      out.push({ path: acc, name: parsed.parts[i] });
    }
  }
  return out;
}

/**
 * 瓦片是否命中当前搜索词与左侧智能分类。
 * 只用于画布聚光高亮：不重算布局、不切回列表。
 */
export function tileMatchesQuery(
  tile: TreemapTileView, queryLower: string, activeMask: number
): boolean {
  const needle: string = queryLower.trim().toLowerCase();
  const nameOk: boolean = needle.length === 0 || tile.name.toLowerCase().includes(needle);
  const kindOk: boolean = activeMask === KIND_ALL || (tile.kind & activeMask) !== 0;
  return nameOk && kindOk;
}

/* ------------------------------------------------------------------ *
 * M4：动效与滚轮的纯计算。必须在 domain 层，才能被 node 护栏实测。    *
 * ------------------------------------------------------------------ */

export function easeOutCubic(t: number): number {
  const x: number = clampNumber(t, 0, 1, 0);
  return 1 - Math.pow(1 - x, 3);
}

export function easeInOutCubic(t: number): number {
  const x: number = clampNumber(t, 0, 1, 0);
  return x < 0.5 ? 4 * x * x * x : 1 - Math.pow(-2 * x + 2, 3) / 2;
}

/** 相机逐字段插值。t 为原始进度，缓动由调用方选择。 */
export function lerpView(a: ViewTransform, b: ViewTransform, t: number): ViewTransform {
  const x: number = clampNumber(t, 0, 1, 0);
  return {
    scale: a.scale + (b.scale - a.scale) * x,
    ox: a.ox + (b.ox - a.ox) * x,
    oy: a.oy + (b.oy - a.oy) * x
  };
}

/** 矩形逐字段插值，供按 tile.id 匹配的形变动画使用。 */
export function lerpRect(a: TileRect, b: TileRect, t: number): TileRect {
  const x: number = clampNumber(t, 0, 1, 0);
  return {
    x: a.x + (b.x - a.x) * x,
    y: a.y + (b.y - a.y) * x,
    w: a.w + (b.w - a.w) * x,
    h: a.h + (b.h - a.h) * x
  };
}

/**
 * 由瓦片的旧屏幕矩形反推相机：让新布局的 (0,0)-(w,h) 恰好落在旧矩形内。
 * 下钻动画从这个变换插值到单位变换，视觉上就是「旧块放大铺满视口」。
 */
export function viewFromRect(rect: TileRect, width: number, height: number): ViewTransform {
  const safeW: number = Math.max(1, width);
  const safeH: number = Math.max(1, height);
  // 动画起始帧允许 scale < 1（旧瓦片比视口小），这是临时绘制变换，
  // 不受交互相机 scale ∈ [1, max] 的约束；动画结束时应回到单位变换。
  const rawScale: number = Math.min(rect.w / safeW, rect.h / safeH);
  const scale: number = Number.isFinite(rawScale) && rawScale > 0 ? rawScale : 1;
  return { scale: scale, ox: -rect.x / scale, oy: -rect.y / scale };
}

/**
 * 把滚轮原始轴值归一化成「格数」，向上为负、向下为正。
 * 离散鼠标滚轮有 scrollStep，直接除掉；触控板没有，用 120vp 作为一格。
 */
export function normalizeWheelSteps(axisValue: number, scrollStep: number): number {
  if (!Number.isFinite(axisValue)) {
    return 0;
  }
  const step: number = Number.isFinite(scrollStep) && scrollStep > 0 ? scrollStep : 120;
  const raw: number = axisValue / step;
  if (!Number.isFinite(raw)) {
    return 0;
  }
  // 单次事件严格限幅在 1.5 格以内：防止鸿蒙 2in1 滚轮/触控板大轴值导致一格直接跳穿目录。
  return Math.max(-1.5, Math.min(1.5, raw));
}

/**
 * 几何占比穿层判定：当直接子目录在屏幕上被放大到足够大时才自然进入下一层。
 *
 * - 至少放大到 1.45×（避免原本就很大的目录轻轻碰 1 格就误进）；
 * - 满足任一视觉铺满条件即穿层：面积占比 >= 55%、任一边长覆盖 >= 88%、或倍率达到 3.2× 保底。
 */
export function shouldDrillByCoverage(
  scale: number,
  dirW: number,
  dirH: number,
  viewW: number,
  viewH: number,
  cooling: boolean
): boolean {
  if (cooling || scale < 1.45 || dirW <= 0 || dirH <= 0 || viewW <= 0 || viewH <= 0) {
    return false;
  }
  if (scale >= 3.2) {
    return true;
  }
  const sw: number = dirW * scale;
  const sh: number = dirH * scale;
  const areaRatio: number = (sw * sh) / (viewW * viewH);
  const sideRatio: number = Math.max(sw / viewW, sh / viewH);
  return areaRatio >= 0.55 || sideRatio >= 0.88;
}

/** 放大穿层：必须同时越过阈值、光标下有可进入目录，且冷却已结束。 */
export function shouldDrillThrough(scale: number, hasDir: boolean, cooling: boolean): boolean {
  return !cooling && hasDir && scale >= TREEMAP_DRILL_SCALE;
}

/** 回退：已归位到 1× 后继续向下滚累计到阈值，且不在冷却期。 */
export function shouldStepBack(scale: number, downSteps: number, cooling: boolean): boolean {
  return !cooling && scale <= TREEMAP_RESET_SCALE && downSteps >= 2;
}

/** 当前目录的父路径；根目录下返回空串。面包屑压缩规则与工具栏保持一致。 */
export function parentPathOf(path: string, indexedRoots: string[]): string {
  const crumbs: Breadcrumb[] = buildBreadcrumbs(path, indexedRoots);
  if (crumbs.length <= 1) {
    return '';
  }
  return crumbs[crumbs.length - 2].path;
}

/* ------------------------------------------------------------------ *
 * 空间分布与扫描范围同步：下钻根失效时的回退选择（P2-07）。          *
 * ------------------------------------------------------------------ */

/** path 是否等于某个扫描根或位于其下（空 path 表示虚拟根「全部目录」，恒为有效）。 */
export function pathWithinRoots(path: string, indexedRoots: string[]): boolean {
  const normalized: string = normalizePath(path);
  if (normalized.length === 0) {
    return true;
  }
  for (const raw of indexedRoots) {
    const root: string = normalizePath(raw);
    if (root.length === 0) {
      continue;
    }
    const prefix: string = root.endsWith('/') ? root : `${root}/`;
    if (normalized === root || normalized.startsWith(prefix)) {
      return true;
    }
  }
  return false;
}

/** 当前下钻目录所属的扫描根（取最长前缀）；没有匹配返回空串（回退到「全部目录」）。 */
export function containingScanRoot(path: string, indexedRoots: string[]): string {
  const normalized: string = normalizePath(path);
  let best: string = '';
  for (const raw of indexedRoots) {
    const root: string = normalizePath(raw);
    if (root.length === 0) {
      continue;
    }
    const prefix: string = root.endsWith('/') ? root : `${root}/`;
    if (normalized === root || normalized.startsWith(prefix)) {
      if (root.length > best.length) {
        best = root;
      }
    }
  }
  return best;
}

/**
 * 计算下一次重算应使用的 Treemap 根。
 *
 * - 当前根不在扫描范围内（范围缩小、根被移除、范围清空）→ 退回 `''`（全部目录）；
 * - 当前根仍在范围内、但返回空布局且它本身不是扫描根（下钻目录被删/改名/清空）→
 *   退回其所属扫描根；已是扫描根则保留（合法的空目录不反复回退）；
 * - 其余保持当前根。`resultIsEmpty` 由调用方按「无瓦片且 totalFiles/totalBytes 均为 0」判定。
 */
export function chooseTreemapFallbackRoot(
  currentRoot: string,
  indexedRoots: string[],
  resultIsEmpty: boolean
): string {
  const normalized: string = normalizePath(currentRoot);
  if (normalized.length === 0) {
    return '';
  }
  const roots: string[] = indexedRoots.filter((root: string): boolean => normalizePath(root).length > 0);
  if (roots.length === 0 || !pathWithinRoots(normalized, roots)) {
    return '';
  }
  if (!resultIsEmpty) {
    return normalized;
  }
  const owner: string = containingScanRoot(normalized, roots);
  if (owner.length > 0 && owner !== normalized) {
    return owner;
  }
  return normalized;
}
