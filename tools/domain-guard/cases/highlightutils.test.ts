import {
  buildHighlightSegments,
  sameRanges,
} from '../.build/common/util/HighlightUtils.ts';
import type { HighlightSegment } from '../.build/common/model/SearchModels.ts';
import { describe, it, expect } from '../harness.ts';

function text(segments: HighlightSegment[]): string {
  return segments.map((s) => s.text).join('');
}

function highlighted(segments: HighlightSegment[]): string[] {
  return segments.filter((s) => s.highlight).map((s) => s.text);
}

/** 每个 UTF-16 码元是否高亮（'1' = 高亮）。用于断言重叠/相邻区间的实际着色结果。 */
function highlightMask(segments: HighlightSegment[]): string {
  return segments.map((s) => (s.highlight ? '1' : '0').repeat(s.text.length)).join('');
}

describe('HighlightUtils / sameRanges', () => {
  it('长度或任一区间端点不同即视为不等', () => {
    expect(sameRanges([], [])).assertTrue();
    expect(sameRanges([{ start: 0, end: 2 }], [{ start: 0, end: 2 }])).assertTrue();
    expect(sameRanges([{ start: 0, end: 2 }], [])).assertFalse();
    expect(sameRanges([{ start: 0, end: 2 }], [{ start: 0, end: 3 }])).assertFalse();
    expect(sameRanges([{ start: 0, end: 2 }], [{ start: 1, end: 2 }])).assertFalse();
  });
});

describe('HighlightUtils / buildHighlightSegments', () => {
  it('无区间时返回整段非高亮文本', () => {
    expect(buildHighlightSegments('报告.pdf', [])).assertArray([
      { text: '报告.pdf', highlight: false },
    ]);
  });

  it('单区间按前后文切成三段', () => {
    const segs = buildHighlightSegments('annual-report.pdf', [{ start: 7, end: 13 }]);
    expect(segs).assertArray([
      { text: 'annual-', highlight: false },
      { text: 'report', highlight: true },
      { text: '.pdf', highlight: false },
    ]);
  });

  it('多区间分别高亮且保持文本拼接完整', () => {
    const name = '2026_report_final.pdf';
    const segs = buildHighlightSegments(name, [{ start: 0, end: 4 }, { start: 12, end: 17 }]);
    expect(highlighted(segs)).assertArray(['2026', 'final']);
    expect(text(segs)).assertEqual(name);
  });

  it('重叠区间会按游标合并，不会重复输出字符', () => {
    const name = 'abcdefg';
    const segs = buildHighlightSegments(name, [{ start: 1, end: 4 }, { start: 2, end: 6 }]);
    // 两段高亮可能被拆成相邻的多个 highlight Span（渲染效果相同），
    // 但每个字符只能出现一次，且并集覆盖 [1, 6)。
    expect(highlighted(segs).join('')).assertEqual('bcdef');
    expect(highlightMask(segs)).assertEqual('0111110');
    expect(text(segs)).assertEqual(name);
  });

  it('相邻区间合并为一段连续高亮', () => {
    const segs = buildHighlightSegments('abcdef', [{ start: 1, end: 3 }, { start: 3, end: 5 }]);
    expect(highlighted(segs).join('')).assertEqual('bcde');
    expect(highlightMask(segs)).assertEqual('011110');
    expect(text(segs)).assertEqual('abcdef');
  });

  it('被前一区间完全包含的区间不会产生空高亮段', () => {
    const segs = buildHighlightSegments('abcdef', [{ start: 1, end: 5 }, { start: 2, end: 3 }]);
    expect(segs).assertArray([
      { text: 'a', highlight: false },
      { text: 'bcde', highlight: true },
      { text: 'f', highlight: false },
    ]);
  });

  it('越界区间会被裁剪到文件名长度内', () => {
    const segs = buildHighlightSegments('abc', [{ start: 1, end: 99 }]);
    expect(segs).assertArray([
      { text: 'a', highlight: false },
      { text: 'bc', highlight: true },
    ]);
    const outOfRange = buildHighlightSegments('abc', [{ start: 10, end: 20 }]);
    expect(outOfRange).assertArray([{ text: 'abc', highlight: false }]);
  });

  it('整名命中只有一个高亮段；空文件名也不崩溃', () => {
    expect(buildHighlightSegments('report', [{ start: 0, end: 6 }])).assertArray([
      { text: 'report', highlight: true },
    ]);
    expect(buildHighlightSegments('', [{ start: 0, end: 3 }])).assertArray([]);
  });

  it('起始大于结束的非法区间不产生高亮也不丢文本', () => {
    const segs = buildHighlightSegments('abcdef', [{ start: 4, end: 2 }]);
    expect(highlighted(segs)).assertArray([]);
    expect(text(segs)).assertEqual('abcdef');
  });

  it('UTF-16 码元区间能完整包住 Emoji 代理对', () => {
    // 'a😀b' 在 UTF-16 下长度为 4：'a'=0，'😀'=1..3，'b'=3。
    const name = 'a😀b';
    const segs = buildHighlightSegments(name, [{ start: 1, end: 3 }]);
    expect(segs).assertArray([
      { text: 'a', highlight: false },
      { text: '😀', highlight: true },
      { text: 'b', highlight: false },
    ]);
    expect(text(segs)).assertEqual(name);
  });
});
