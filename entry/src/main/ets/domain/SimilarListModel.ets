export type SimilarSectionState = 'hidden' | 'collapsed' | 'expanded' | 'auto_fallback';

export type SimilarRowKind = 'primary' | 'header' | 'similar';

export interface SimilarRowRef {
  readonly kind: SimilarRowKind;
  readonly index: number;
}

export interface SimilarMappingInput {
  readonly primaryCount: number;
  readonly similarCount: number;
  readonly state: SimilarSectionState;
}

/**
 * 「相似结果」按需折叠行纯状态与索引映射模型：
 * - 主结果占 `[0 .. primaryCount - 1]`
 * - 当 `state !== 'hidden'` 时，折叠/提示头占 `row === primaryCount`
 * - 当 `state === 'expanded' || state === 'auto_fallback'` 且 `similarCount > 0` 时，
 *   相似结果占 `[primaryCount + 1 .. primaryCount + similarCount]`
 *
 * 状态语义（P3-03）：
 * - `hidden`：不提供相似结果（无普通词或严格字面）；
 * - `collapsed`：可展开，但尚未加载/已收起；
 * - `expanded`：用户手动展开（或后台刷新保持展开），必有命中；
 * - `auto_fallback`：主结果为 0 时的自动兜底提示，**不可折叠**（头部无 chevron、不响应点击/回车），
 *   只在有相似命中时成立；0 命中必须回到 `hidden`。
 */
export class SimilarListModel {
  static hasHeaderRow(state: SimilarSectionState): boolean {
    return state !== 'hidden';
  }

  /**
   * 相似命中是否真的展示。`similarCount` 省略（默认 -1）表示调用方未提供数量；
   * 显式传 0 时任何状态都不展示相似行，避免 0 命中停留在空展开态。
   */
  static showsSimilarHits(state: SimilarSectionState, similarCount: number = -1): boolean {
    if (state !== 'expanded' && state !== 'auto_fallback') {
      return false;
    }
    return similarCount !== 0;
  }

  static totalRows(input: SimilarMappingInput): number {
    if (input.state === 'hidden') {
      return input.primaryCount;
    }
    const similarVisible = SimilarListModel.showsSimilarHits(input.state, input.similarCount)
      ? input.similarCount
      : 0;
    return input.primaryCount + 1 + similarVisible;
  }

  static isHeaderRow(row: number, input: SimilarMappingInput): boolean {
    return input.state !== 'hidden' && row === input.primaryCount;
  }

  /** 将虚拟行下标映射为：主结果下标 (`index >= 0`)、折叠头 (`index === -1`) 或相似结果下标 (`index >= 0`)。 */
  static resolveRow(row: number, input: SimilarMappingInput): SimilarRowRef | null {
    if (row < 0) {
      return null;
    }
    if (row < input.primaryCount) {
      return { kind: 'primary', index: row };
    }
    if (input.state === 'hidden') {
      return null;
    }
    if (row === input.primaryCount) {
      return { kind: 'header', index: -1 };
    }
    if (SimilarListModel.showsSimilarHits(input.state, input.similarCount)) {
      const simIdx = row - input.primaryCount - 1;
      if (simIdx >= 0 && simIdx < input.similarCount) {
        return { kind: 'similar', index: simIdx };
      }
    }
    return null;
  }

  static canOfferSimilar(queryText: string, strictLiteral: boolean): boolean {
    const trimmed = queryText.trim();
    return trimmed.length > 0 && !strictLiteral;
  }

  /** 折叠头是否可交互：仅 collapsed/expanded 可点击或回车展开/收起；auto_fallback 是只读兜底提示。 */
  static isHeaderInteractive(state: SimilarSectionState): boolean {
    return state === 'collapsed' || state === 'expanded';
  }

  static nextStateOnToggle(current: SimilarSectionState): SimilarSectionState {
    if (current === 'collapsed') {
      return 'expanded';
    }
    if (current === 'expanded') {
      return 'collapsed';
    }
    return current;
  }

  /**
   * 相似结果拉取完成后的状态迁移（P3-03）：
   * - 有命中：autoFallback → `auto_fallback`；否则 `expanded`；
   * - 无命中：autoFallback → `hidden`（不显示 0 条兜底头）；否则 `collapsed`（`fetchSimilarHits(false)`
   *   返回 [] 不得停留在 `expanded`）。
   */
  static resolveAfterFetch(autoFallback: boolean, hitCount: number): SimilarSectionState {
    if (hitCount > 0) {
      return autoFallback ? 'auto_fallback' : 'expanded';
    }
    return autoFallback ? 'hidden' : 'collapsed';
  }

  /**
   * 主结果到达后相似区的目标状态（必须在 applyHits 选中对账之前落定，P1-08）：
   * - 当前查询不可提供相似（无普通词/严格字面）：`hidden`；
   * - 主结果为 0：`auto_fallback`（乐观占位，避免先闪通用空态；随后由 resolveAfterFetch 落定）；
   * - 主结果 > 0：用户发起的新搜索一律 `collapsed`（丢弃旧相似选中）；后台刷新保持 `expanded` 或 `collapsed`。
   */
  static resolveAfterPrimary(
    current: SimilarSectionState,
    canOffer: boolean,
    primaryTotal: number,
    userInitiated: boolean
  ): SimilarSectionState {
    if (!canOffer) {
      return 'hidden';
    }
    if (primaryTotal <= 0) {
      return 'auto_fallback';
    }
    if (userInitiated) {
      return 'collapsed';
    }
    return current === 'expanded' ? 'expanded' : 'collapsed';
  }
}
