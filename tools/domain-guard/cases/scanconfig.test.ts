import { ScanConfig } from '../.build/domain/ScanConfig.ts';
import { sameSet, canonicalSet } from '../.build/common/util/SetCompare.ts';
import { describe, it, expect } from '../harness.ts';

describe('SetCompare', () => {
  it('顺序不同视为相同', () => {
    expect(sameSet(['b', 'a'], ['a', 'b'])).assertTrue();
  });

  it('重复元素视为相同', () => {
    expect(sameSet(['a', 'a', 'b'], ['a', 'b'])).assertTrue();
  });

  it('少一个元素视为不同', () => {
    expect(sameSet(['a', 'b'], ['a'])).assertFalse();
  });

  it('空集与空集相同', () => {
    expect(sameSet([], [])).assertTrue();
  });

  it('规范化结果去重且有序', () => {
    expect(canonicalSet(['b', 'a', 'b'])).assertArray(['a', 'b']);
  });
});

describe('ScanConfig', () => {
  it('三个数组顺序变化不影响相等判定', () => {
    const a = ScanConfig.of(['/u', '/d'], ['node_modules', 'build'], ['/u/x']);
    const b = ScanConfig.of(['/d', '/u'], ['build', 'node_modules'], ['/u/x']);
    expect(a.equals(b)).assertTrue();
  });

  it('排除名单少一项即判定为变化', () => {
    const a = ScanConfig.of(['/u'], ['node_modules'], []);
    const b = ScanConfig.of(['/u'], [], []);
    expect(a.equals(b)).assertFalse();
  });

  it('根目录变化即判定为变化', () => {
    const a = ScanConfig.of(['/u'], [], []);
    const b = ScanConfig.of(['/u', '/d'], [], []);
    expect(a.equals(b)).assertFalse();
  });

  it('路径级排除变化会被识别', () => {
    const a = ScanConfig.of(['/u'], [], ['/u/skip']);
    const b = ScanConfig.of(['/u'], [], []);
    expect(a.equals(b)).assertFalse();
  });

  it('空配置可被识别', () => {
    expect(ScanConfig.of([], [], []).isEmpty()).assertTrue();
  });
});
