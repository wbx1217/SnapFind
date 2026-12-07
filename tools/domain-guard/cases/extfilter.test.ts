import { formatExtInput, normalizeExtInput } from '../.build/domain/ExtFilter.ts';
import { extMatchesMask, extsMatchMask, kindOfExt } from '../.build/domain/ExtTable.ts';
import { describe, it, expect } from '../harness.ts';

/**
 * 后缀输入的归一化。
 *
 * 核心约束：用户在输入框里写什么形式都要能工作 ——
 * `pdf` / `.pdf` / `PDF` / `*.pdf` / `pdf, jpg` / `pdf jpg` 都是同一个意思。
 * 归一化后统一成「不含点、全小写、去重」的数组。
 *
 * 说明：本仓库的 harness 只有 assertEqual / assertTrue（非 jest 风格），
 * 断言数组时统一用 join(',') 转成字符串比较。
 */
function show(items: string[]): string {
  return items.join(',');
}

describe('normalizeExtInput', () => {
  it('单个后缀原样保留', () => {
    expect(show(normalizeExtInput('pdf'))).assertEqual('pdf');
  });

  it('自动去掉前缀点', () => {
    expect(show(normalizeExtInput('.pdf'))).assertEqual('pdf');
    expect(show(normalizeExtInput('..pdf'))).assertEqual('pdf');
  });

  it('自动去掉 glob 星号', () => {
    expect(show(normalizeExtInput('*.pdf'))).assertEqual('pdf');
    expect(show(normalizeExtInput('*pdf'))).assertEqual('pdf');
  });

  it('大写转小写', () => {
    expect(show(normalizeExtInput('PDF'))).assertEqual('pdf');
    expect(show(normalizeExtInput('PdF'))).assertEqual('pdf');
  });

  it('逗号/空格/分号/竖线都当分隔符', () => {
    expect(show(normalizeExtInput('pdf,jpg'))).assertEqual('pdf,jpg');
    expect(show(normalizeExtInput('pdf, jpg'))).assertEqual('pdf,jpg');
    expect(show(normalizeExtInput('pdf jpg'))).assertEqual('pdf,jpg');
    expect(show(normalizeExtInput('pdf;jpg'))).assertEqual('pdf,jpg');
    expect(show(normalizeExtInput('pdf|jpg'))).assertEqual('pdf,jpg');
    expect(show(normalizeExtInput('pdf，jpg'))).assertEqual('pdf,jpg');
  });

  it('去重且保序', () => {
    expect(show(normalizeExtInput('pdf,PDF,.pdf'))).assertEqual('pdf');
    expect(show(normalizeExtInput('jpg,pdf,jpg'))).assertEqual('jpg,pdf');
  });

  it('空输入与纯分隔符返回空数组', () => {
    expect(normalizeExtInput('').length).assertEqual(0);
    expect(normalizeExtInput('   ').length).assertEqual(0);
    expect(normalizeExtInput(',,,').length).assertEqual(0);
    expect(normalizeExtInput('.').length).assertEqual(0);
  });

  it('尾部多余的点被去掉', () => {
    expect(show(normalizeExtInput('pdf.'))).assertEqual('pdf');
  });

  it('允许 tar.gz 这类复合后缀', () => {
    // 归一化本身不做「取最后一段」的判断，`tar.gz` 原样保留；
    // 匹配时用 endsWith('.tar.gz') 仍然成立。
    expect(show(normalizeExtInput('tar.gz'))).assertEqual('tar.gz');
  });
});

describe('formatExtInput', () => {
  it('用逗号加空格连接', () => {
    expect(formatExtInput(['pdf', 'jpg'])).assertEqual('pdf, jpg');
    expect(formatExtInput([])).assertEqual('');
  });

  it('回填后再归一化得到同一结果（幂等）', () => {
    const original: string[] = ['pdf', 'jpg'];
    expect(show(normalizeExtInput(formatExtInput(original)))).assertEqual(show(original));
  });
});

describe('ExtTable', () => {
  it('认识的扩展名给出类型位', () => {
    expect(kindOfExt('pdf')).assertEqual(1 << 0);
    expect(kindOfExt('csv')).assertEqual(1 << 0);
    expect(kindOfExt('log')).assertEqual(1 << 0);
    expect(kindOfExt('png')).assertEqual(1 << 1);
    expect(kindOfExt('rs')).assertEqual(1 << 5);
    expect(kindOfExt('ets')).assertEqual(1 << 5);
    expect(kindOfExt('vue')).assertEqual(1 << 5);
    expect(kindOfExt('svelte')).assertEqual(1 << 5);
    expect(kindOfExt('PDF')).assertEqual(1 << 0);
  });

  it('不认识的扩展名返回 0', () => {
    expect(kindOfExt('mycustom')).assertEqual(0);
    expect(kindOfExt('')).assertEqual(0);
  });

  it('不受原型链键影响', () => {
    expect(kindOfExt('constructor')).assertEqual(0);
    expect(kindOfExt('toString')).assertEqual(0);
  });

  it('后缀与类型掩码的相容判断', () => {
    const DOC: number = 1 << 0;
    const IMAGE: number = 1 << 1;
    const ALL: number = 0xffffffff;
    expect(extMatchesMask('pdf', DOC)).assertTrue();
    expect(extMatchesMask('pdf', IMAGE)).assertEqual(false);
    expect(extMatchesMask('pdf', ALL)).assertTrue();
    // 不认识的扩展名一律相容，避免系统表限制用户的自定义后缀
    expect(extMatchesMask('myext', IMAGE)).assertTrue();
  });
});

/**
 * 「一组后缀」与胶囊是否相容 —— 这是唯一收敛后的实现（原 ViewModel 私有版）。
 *
 * 语义是「当前胶囊能不能命中至少一个后缀」：只要有一个命中就相容，
 * Rust 取交集后仍有结果可看。不是「有一个不属于就冲突」。
 */
describe('extsMatchMask（任一命中即相容）', () => {
  const DOC: number = 1 << 0;
  const IMAGE: number = 1 << 1;
  const ALL: number = 0xffffffff;

  it('有交集即相容：图片胶囊 + pdf,jpg（jpg 命中）', () => {
    expect(extsMatchMask(['pdf', 'jpg'], IMAGE)).assertTrue();
  });

  it('完全无交集才冲突：图片胶囊 + pdf,txt', () => {
    expect(extsMatchMask(['pdf', 'txt'], IMAGE)).assertEqual(false);
  });

  it('空后缀列表不构成约束，视为相容', () => {
    expect(extsMatchMask([], IMAGE)).assertTrue();
  });

  it('KIND_ALL 永远相容', () => {
    expect(extsMatchMask(['pdf', 'jpg'], ALL)).assertTrue();
  });

  it('未知后缀视为相容，不作为冲突依据', () => {
    expect(extsMatchMask(['myext'], IMAGE)).assertTrue();
    expect(extsMatchMask(['myext', 'pdf'], IMAGE)).assertTrue();
  });

  it('大小写不敏感', () => {
    expect(extsMatchMask(['PDF'], DOC)).assertTrue();
  });
});
