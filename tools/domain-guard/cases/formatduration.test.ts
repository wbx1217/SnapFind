import { formatDuration } from '../.build/common/util/FormatUtils.ts';
import { describe, it, expect } from '../harness.ts';

describe('formatDuration', () => {
  it('亚毫秒不显示 0 ms', () => {
    expect(formatDuration(0)).assertEqual('<1 ms');
    expect(formatDuration(0.4)).assertEqual('<1 ms');
  });

  it('毫秒取整', () => {
    expect(formatDuration(1)).assertEqual('1 ms');
    expect(formatDuration(12.6)).assertEqual('13 ms');
    expect(formatDuration(999)).assertEqual('999 ms');
  });

  it('一秒以上换秒，十秒以上不再带小数', () => {
    expect(formatDuration(1000)).assertEqual('1.0 s');
    expect(formatDuration(1400)).assertEqual('1.4 s');
    expect(formatDuration(9900)).assertEqual('9.9 s');
    expect(formatDuration(10000)).assertEqual('10 s');
    expect(formatDuration(59000)).assertEqual('59 s');
  });

  it('一分钟以上换分钟', () => {
    expect(formatDuration(60000)).assertEqual('1.0 min');
    expect(formatDuration(90000)).assertEqual('1.5 min');
  });

  it('非法值给占位符而不是 NaN', () => {
    expect(formatDuration(-1)).assertEqual('—');
    expect(formatDuration(Number.POSITIVE_INFINITY)).assertEqual('—');
  });
});
