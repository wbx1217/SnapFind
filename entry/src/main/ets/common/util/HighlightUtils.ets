import { HighlightSegment, MatchRangeLocal } from '../model/SearchModels';

/**
 * 两组高亮区间是否等价。
 *
 * 用途是「同一条结果重新搜到后，要不要重绘」：ranges 是 @Trace 字段，
 * 每次搜索都赋一个新数组就会让可见行全部重绘，扫描期间每 500ms 一次，纯浪费。
 */
export function sameRanges(a: MatchRangeLocal[], b: MatchRangeLocal[]): boolean {
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    if (a[i].start !== b[i].start || a[i].end !== b[i].end) {
      return false;
    }
  }
  return true;
}

/** 把引擎回传的 UTF-16 高亮区间转换成可渲染的 Span 分段。 */
export function buildHighlightSegments(name: string, ranges: MatchRangeLocal[]): HighlightSegment[] {
  const segments: HighlightSegment[] = [];
  if (ranges.length === 0) {
    segments.push({ text: name, highlight: false });
    return segments;
  }

  let cursor = 0;
  for (let i = 0; i < ranges.length; i++) {
    const range: MatchRangeLocal = ranges[i];
    const start = Math.max(cursor, Math.min(range.start, name.length));
    const end = Math.max(start, Math.min(range.end, name.length));
    if (start > cursor) {
      segments.push({ text: name.slice(cursor, start), highlight: false });
    }
    if (end > start) {
      segments.push({ text: name.slice(start, end), highlight: true });
    }
    cursor = end;
  }
  if (cursor < name.length) {
    segments.push({ text: name.slice(cursor), highlight: false });
  }
  return segments;
}
