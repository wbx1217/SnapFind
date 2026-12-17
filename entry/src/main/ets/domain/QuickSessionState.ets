import { QueryToken } from './QueryTokens';

/** 收起原因：决定 10 秒内再次唤起时是否保留输入。 */
export type DismissReason = 'light_dismiss' | 'escape' | 'hotkey_toggle' | 'executed' | 'handoff';

/** 浮窗视觉阶段：零态单行、有词无结果空态、或 1..7 条结果展开态。 */
export type QuickVisualPhase = 'zero' | 'empty' | 'results';

export type ReinvokeDecision = 'keep_and_select' | 'keep' | 'reset';

export interface HandoffPayload {
  rawQuery: string;
  tokens: QueryToken[];
  typeMask: number;
}

export const QUICK_MAX_HITS: number = 7;
export const QUICK_WINDOW_WIDTH_VP: number = 560;
export const QUICK_REMEMBER_WINDOW_MS: number = 10_000;

/** 零态单行高度（vp）：与 HarmonyOS 2in1 自由窗冷启动实测最小初始高度 72vp 对齐，彻底消除首次唤起缩小闪烁。 */
export const QUICK_HEIGHT_ZERO_VP: number = 72;
/** 结果区目标高度绝对上限（大屏/高分屏下也不超过该值）。 */
export const QUICK_MAX_HEIGHT_VP: number = 640;
/** 结果区高度最多占可用显示高度的比例：小屏（如 1366×768@150%）下避免 7 条结果溢出屏幕底部。 */
export const QUICK_MAX_HEIGHT_RATIO: number = 0.72;
/** 浮窗顶部定位：可用显示高度约 20%，并保留最小顶部安全距离。 */
export const QUICK_TOP_RATIO: number = 0.2;
export const QUICK_MIN_TOP_VP: number = 48;
const QUICK_SCOPE_BAR_VP: number = 36;
const QUICK_EMPTY_BODY_VP: number = 68;
const QUICK_SIMILAR_BANNER_VP: number = 26;
const QUICK_ROW_HEIGHT_VP: number = 46;
/** 列表上下内边距 12vp + 两条 0.5vp 分隔线 + 外层 0.6vp×2 边框与亚像素余量，确保 7 条结果完全撑开无裁切。 */
const QUICK_LIST_PADDING_VP: number = 16;
const QUICK_FOOTER_VP: number = 34;

export function resolveVisualPhase(hasQueryOrTokens: boolean, hitCount: number): QuickVisualPhase {
  if (!hasQueryOrTokens) {
    return 'zero';
  }
  return hitCount > 0 ? 'results' : 'empty';
}

/** 浮窗顶部 y 坐标（vp）：按当前显示高度定位，避免依赖主屏/默认屏固定比例。 */
export function computeQuickTopVp(displayHeightVp: number): number {
  const safeHeight = displayHeightVp > 0 ? displayHeightVp : 900;
  return Math.max(QUICK_MIN_TOP_VP, Math.round(safeHeight * QUICK_TOP_RATIO));
}

/** 浮窗允许的最大高度（vp）：不超过 640vp，且不超过可用显示高度的 72%，确保底部始终在屏幕内。 */
export function computeQuickMaxHeightVp(displayHeightVp: number): number {
  const safeHeight = displayHeightVp > 0 ? displayHeightVp : 900;
  const ratioCap = Math.floor(safeHeight * QUICK_MAX_HEIGHT_RATIO);
  return Math.max(QUICK_HEIGHT_ZERO_VP, Math.min(QUICK_MAX_HEIGHT_VP, ratioCap));
}

/** 将期望高度夹紧到 [单行高度, 当前显示器允许的最大高度]。 */
export function clampQuickHeightVp(heightVp: number, maxHeightVp: number): number {
  const safeMax = Math.max(QUICK_HEIGHT_ZERO_VP, Math.floor(maxHeightVp));
  const rounded = Number.isFinite(heightVp) ? Math.round(heightVp) : QUICK_HEIGHT_ZERO_VP;
  return Math.max(QUICK_HEIGHT_ZERO_VP, Math.min(rounded, safeMax));
}

export function computeWindowHeightVp(
  phase: QuickVisualPhase,
  hitCount: number,
  isSimilarFallback: boolean,
  maxHeightVp: number = QUICK_MAX_HEIGHT_VP
): number {
  if (phase === 'zero') {
    return QUICK_HEIGHT_ZERO_VP;
  }
  const safeMax = Math.max(QUICK_HEIGHT_ZERO_VP, Math.floor(maxHeightVp));
  if (phase === 'empty') {
    return Math.min(QUICK_HEIGHT_ZERO_VP + QUICK_SCOPE_BAR_VP + QUICK_EMPTY_BODY_VP, safeMax);
  }
  const clamped = Math.max(1, Math.min(QUICK_MAX_HITS, Math.floor(hitCount)));
  const banner = isSimilarFallback ? QUICK_SIMILAR_BANNER_VP : 0;
  const desired = QUICK_HEIGHT_ZERO_VP + QUICK_SCOPE_BAR_VP + banner + clamped * QUICK_ROW_HEIGHT_VP +
    QUICK_LIST_PADDING_VP + QUICK_FOOTER_VP;
  return Math.max(QUICK_HEIGHT_ZERO_VP, Math.min(desired, safeMax));
}

export function buildHandoffPayload(
  rawQuery: string,
  tokens: QueryToken[],
  typeMask: number
): HandoffPayload {
  const clonedTokens: QueryToken[] = [];
  for (let i = 0; i < tokens.length; i++) {
    const t = tokens[i];
    const cloned: QueryToken = {
      id: t.id,
      facet: t.facet,
      raw: t.raw,
      label: t.label
    };
    clonedTokens.push(cloned);
  }
  return {
    rawQuery,
    tokens: clonedTokens,
    typeMask
  };
}

/**
 * 快速搜索会话纯状态机：
 * - 10 秒智能记忆窗口（临时失焦/Esc 在 10 秒内再唤起保留并全选；超时或已执行打开/移交主窗则清空回零态）
 * - Light Dismiss 抑制计数（右键菜单、快捷预览或删除弹窗开启时暂停失焦收起，关闭后恢复）
 */
export class QuickSessionState {
  private lastDismissAt: number = -1;
  private lastDismissReason: DismissReason | null = null;
  private dismissHoldCount: number = 0;

  recordDismiss(reason: DismissReason, nowMs: number): void {
    this.lastDismissAt = nowMs;
    this.lastDismissReason = reason;
  }

  decideReinvoke(nowMs: number, hasQueryOrTokens: boolean): ReinvokeDecision {
    if (!hasQueryOrTokens) {
      return 'reset';
    }
    // 首次创建窗口尚未发生过任何收起，但用户已抢在 WINDOW_ACTIVE 前输入：保留用户输入且不全选，避免覆盖正在打的字。
    if (this.lastDismissReason === null || this.lastDismissAt < 0) {
      return 'keep';
    }
    if (this.lastDismissReason === 'executed' || this.lastDismissReason === 'handoff') {
      return 'reset';
    }
    const elapsed = nowMs - this.lastDismissAt;
    if (elapsed >= 0 && elapsed <= QUICK_REMEMBER_WINDOW_MS) {
      return 'keep_and_select';
    }
    return 'reset';
  }

  holdDismiss(): void {
    this.dismissHoldCount += 1;
  }

  releaseDismiss(): void {
    if (this.dismissHoldCount > 0) {
      this.dismissHoldCount -= 1;
    }
  }

  resetHolds(): void {
    this.dismissHoldCount = 0;
  }

  shouldDismissOnBlur(): boolean {
    return this.dismissHoldCount === 0;
  }
}
