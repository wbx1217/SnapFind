import { expandRootInclude, migrateRootInclude } from '../.build/domain/RootExpansion.ts';
import { SelectionModel } from '../.build/domain/SelectionModel.ts';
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

describe('migrateRootInclude / 根展开迁移保留旧版排除（P2-31）', () => {
  it('根勾选 + 取消某个默认子目录：该子目录不进入展开结果，排除项不丢', () => {
    const result = migrateRootInclude(['/u'], ['/u/Documents'], '/u', DEFAULTS);
    expect(result.includes).assertSet(['/u/Desktop', '/u/Download']);
    expect(result.excludes).assertArray(['/u/Documents']);

    const model = new SelectionModel();
    model.load(result.includes, result.excludes);
    expect(model.getIncludes()).assertSet(['/u/Desktop', '/u/Download']);
    expect(model.isChecked('/u/Documents')).assertFalse();
    expect(model.isChecked('/u/Documents/2026')).assertFalse();
    expect(model.isChecked('/u/Desktop')).assertTrue();
  });

  it('排除项落在仍保留的默认子目录更深处（挖洞）时原样保留并继续生效', () => {
    const result = migrateRootInclude(['/u'], ['/u/Documents/secret'], '/u', DEFAULTS);
    expect(result.includes).assertSet(DEFAULTS);
    expect(result.excludes).assertArray(['/u/Documents/secret']);

    const model = new SelectionModel();
    model.load(result.includes, result.excludes);
    expect(model.getIncludes()).assertSet(DEFAULTS);
    expect(model.getExcludes()).assertArray(['/u/Documents/secret']);
    expect(model.isChecked('/u/Documents/secret')).assertFalse();
    expect(model.isChecked('/u/Documents/公开')).assertTrue();
  });

  it('根之外的其他勾选项保留；根级排除覆盖的默认子目录被剔除', () => {
    const result = migrateRootInclude(['/u', '/d/work'], ['/u/Download'], '/u', DEFAULTS);
    expect(result.includes).assertSet(['/d/work', '/u/Desktop', '/u/Documents']);
    expect(result.excludes).assertArray(['/u/Download']);
    expect(result.includes.includes('/u')).assertFalse();
  });

  it('未勾根时原样返回且不与入参数组共享引用', () => {
    const includes = ['/u/Documents'];
    const excludes = ['/u/Documents/tmp'];
    const result = migrateRootInclude(includes, excludes, '/u', DEFAULTS);
    expect(result.includes).assertArray(['/u/Documents']);
    expect(result.excludes).assertArray(['/u/Documents/tmp']);
    result.includes.push('/mutated');
    result.excludes.push('/mutated');
    expect(includes).assertArray(['/u/Documents']);
    expect(excludes).assertArray(['/u/Documents/tmp']);
  });

  it('展开结果去重，且不重复追加已存在的默认子目录', () => {
    const result = migrateRootInclude(['/u', '/u/Documents', '/u/Desktop'], [], '/u', DEFAULTS);
    expect(result.includes).assertSet(DEFAULTS);
    expect(result.includes.length).assertEqual(3);
  });
});
