import { formatMtime } from '../.build/common/util/FormatUtils.ts';
import { describe, it, expect } from '../harness.ts';

const now: Date = new Date();

describe('formatMtime', () => {
  it('拿不到元数据时给空串，而不是 1970 年', () => {
    expect(formatMtime(0)).assertEqual('');
    expect(formatMtime(-1)).assertEqual('');
    expect(formatMtime(Number.NaN)).assertEqual('');
  });

  it('当天只给时分，补前导零', () => {
    const today: Date = new Date(now.getFullYear(), now.getMonth(), now.getDate(), 9, 5, 0);
    expect(formatMtime(today.getTime() / 1000)).assertEqual('09:05');
    const late: Date = new Date(now.getFullYear(), now.getMonth(), now.getDate(), 23, 59, 0);
    expect(formatMtime(late.getTime() / 1000)).assertEqual('23:59');
  });

  it('今年内省掉年份', () => {
    const d: Date = new Date(now.getFullYear(), 5, 15, 12, 0, 0);
    // 今天恰好是 6 月 15 日时会落进「当天」分支，两种结果都合法。
    const expected: string = (now.getMonth() === 5 && now.getDate() === 15) ? '12:00' : '6月15日';
    expect(formatMtime(d.getTime() / 1000)).assertEqual(expected);
  });

  it('跨年必须带年份，且月日补零', () => {
    const old: Date = new Date(2018, 2, 4, 12, 0, 0);
    expect(formatMtime(old.getTime() / 1000)).assertEqual('2018/03/04');
  });

  it('单位是秒，不是毫秒', () => {
    const d: Date = new Date(2018, 0, 1, 0, 0, 0);
    expect(formatMtime(d.getTime() / 1000)).assertEqual('2018/01/01');
    // 传毫秒会落到几万年之后：单位错了必须看得出来，不能伪装成一个正常日期。
    expect(formatMtime(d.getTime()) === '2018/01/01').assertEqual(false);
  });
});
