import { formatSize } from '../.build/common/util/FormatUtils.ts';
import { describe, it, expect } from '../harness.ts';

describe('formatSize', () => {
  it('0 字节是有效值，不是空串', () => {
    expect(formatSize('0')).assertEqual('0 B');
  });

  it('非法值给空串', () => {
    expect(formatSize('')).assertEqual('');
    expect(formatSize('abc')).assertEqual('');
  });

  it('按量级换单位，保留一位小数', () => {
    expect(formatSize('1')).assertEqual('1 B');
    expect(formatSize('1023')).assertEqual('1023 B');
    expect(formatSize('1024')).assertEqual('1.0 KB');
    expect(formatSize('1536')).assertEqual('1.5 KB');
    expect(formatSize(String(1024 * 1024))).assertEqual('1.0 MB');
    expect(formatSize(String(5 * 1024 * 1024 * 1024))).assertEqual('5.00 GB');
  });
});
