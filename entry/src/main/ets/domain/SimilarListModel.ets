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
 */
export class SimilarListModel {
  static hasHeaderRow(state: SimilarSectionState): boolean {
    return state !== 'hidden';
  }

  static showsSimilarHits(state: SimilarSectionState): boolean {
    return state === 'expanded' || state === 'auto_fallback';
  }

  static totalRows(input: SimilarMappingInput): number {
    if (input.state === 'hidden') {
      return input.primaryCount;
    }
    const similarVisible = SimilarListModel.showsSimilarHits(input.state) ? input.similarCount : 0;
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
    if (SimilarListModel.showsSimilarHits(input.state)) {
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

  static nextStateOnToggle(current: SimilarSectionState): SimilarSectionState {
    if (current === 'collapsed') {
      return 'expanded';
    }
    if (current === 'expanded') {
      return 'collapsed';
    }
    return current;
  }
}
