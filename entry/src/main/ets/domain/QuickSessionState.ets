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

export const QUICK_HEIGHT_ZERO_VP: number = 56;
const QUICK_SCOPE_BAR_VP: number = 36;
const QUICK_EMPTY_BODY_VP: number = 68;
const QUICK_SIMILAR_BANNER_VP: number = 26;
const QUICK_ROW_HEIGHT_VP: number = 46;
const QUICK_LIST_PADDING_VP: number = 12;
const QUICK_FOOTER_VP: number = 34;

export function resolveVisualPhase(hasQueryOrTokens: boolean, hitCount: number): QuickVisualPhase {
  if (!hasQueryOrTokens) {
    return 'zero';
  }
  return hitCount > 0 ? 'results' : 'empty';
}

export function computeWindowHeightVp(
  phase: QuickVisualPhase,
  hitCount: number,
  isSimilarFallback: boolean
): number {
  if (phase === 'zero') {
    return QUICK_HEIGHT_ZERO_VP;
  }
  if (phase === 'empty') {
    return QUICK_HEIGHT_ZERO_VP + QUICK_SCOPE_BAR_VP + QUICK_EMPTY_BODY_VP;
  }
  const clamped = Math.max(1, Math.min(QUICK_MAX_HITS, Math.floor(hitCount)));
  const banner = isSimilarFallback ? QUICK_SIMILAR_BANNER_VP : 0;
  return QUICK_HEIGHT_ZERO_VP + QUICK_SCOPE_BAR_VP + banner + clamped * QUICK_ROW_HEIGHT_VP +
    QUICK_LIST_PADDING_VP + QUICK_FOOTER_VP;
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
