import { expandRootInclude } from '../.build/domain/RootExpansion.ts';
import { describe, it, expect } from '../harness.ts';

const DEFAULTS = ['/u/Desktop', '/u/Documents', '/u/Download'];

describe('expandRootInclude / 根不是可选项', () => {
  it('内存里勾了根 → 展开成默认子目录', () => {
    expect(expandRootInclude(['/u'], '/u', DEFAULTS))
      .assertSet(['/u/Desktop', '/u/Documents', '/u/Download']);
  });

  it('没勾根 → 原样返回', () => {
    const includes = ['/u/Documents'];
    expect(expandRootInclude(includes, '/u', DEFAULTS)).assertSet(['/u/Documents']);
  });

  it('根为空（未授权）→ 原样返回', () => {
    expect(expandRootInclude(['/u'], '', DEFAULTS)).assertSet(['/u']);
  });

  it('根之外还有别的勾选项时，两边都保留', () => {
    expect(expandRootInclude(['/u', '/d/work'], '/u', DEFAULTS))
      .assertSet(['/d/work', '/u/Desktop', '/u/Documents', '/u/Download']);
  });

  it('默认子目录为空时只删掉根，不凭空造路径', () => {
    expect(expandRootInclude(['/u', '/d/work'], '/u', [])).assertSet(['/d/work']);
  });

  it('展开结果里不再包含根自身', () => {
    const result = expandRootInclude(['/u'], '/u', DEFAULTS);
    expect(result.includes('/u')).assertFalse();
  });
});
