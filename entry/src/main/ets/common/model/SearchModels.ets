export interface FilterChip {
  label: string;
  mask: number;
}

export interface HighlightSegment {
  text: string;
  highlight: boolean;
}

// .so 导入类型在严格模式下不便直接用于循环标注，本地保留同构声明。
export interface MatchRangeLocal {
  start: number;
  end: number;
}
