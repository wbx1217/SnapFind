import {
  composeFullQuery,
  extractCompletedTokens,
  hasPlainNameTerm,
  hasStrictLiteralToken,
  parseSingleToken,
  shouldCollapseTokens,
  shouldPopTokenOnBackspace,
  upsertFacetToken,
} from '../.build/domain/QueryTokens.ts';
import { describe, it, expect } from '../harness.ts';

describe('QueryTokens / 语法提取与 IME 保护', () => {
  it('敲空格且非 IME 组合态时自动提取合法语法词为 Token', () => {
    const res = extractCompletedTokens('ext:pdf;docx size:>10mb 报告 ', false);
    expect(res.tokens.length).assertEqual(2);
    expect(res.tokens[0].id).assertEqual('ext:pdf;docx');
    expect(res.tokens[1].id).assertEqual('size:>10mb');
    expect(res.rest).assertEqual('报告 ');
  });

  it('IME 组合态或未敲尾部空格时不提前提取', () => {
    const composing = extractCompletedTokens('ext:pdf ', true);
    expect(composing.tokens.length).assertEqual(0);
    expect(composing.rest).assertEqual('ext:pdf ');

    const typing = extractCompletedTokens('ext:pdf', false);
    expect(typing.tokens.length).assertEqual(0);
    expect(typing.rest).assertEqual('ext:pdf');

    const trailingTyping = extractCompletedTokens('报告 ext:pdf', false);
    expect(trailingTyping.tokens.length).assertEqual(0);
    expect(trailingTyping.rest).assertEqual('报告 ext:pdf');
  });

  it('先输关键词再把光标移到首位插入 ext:pdf + 空格也能提取为胶囊', () => {
    const res = extractCompletedTokens('ext:pdf 报告', false);
    expect(res.tokens.length).assertEqual(1);
    expect(res.tokens[0].id).assertEqual('ext:pdf');
    expect(res.rest).assertEqual('报告');

    const multi = extractCompletedTokens('size:>10mb ext:pdf 年度报告', false);
    expect(multi.tokens.length).assertEqual(2);
    expect(multi.rest).assertEqual('年度报告');

    const fullWidth = extractCompletedTokens('ext：pdf；docx type：图片 dm：今天 报告 ', false);
    expect(fullWidth.tokens.length).assertEqual(3);
    expect(fullWidth.tokens[0].raw).assertEqual('ext:pdf;docx');
    expect(fullWidth.tokens[1].raw).assertEqual('type:图片');
    expect(fullWidth.tokens[2].raw).assertEqual('dm:今天');
    expect(fullWidth.rest).assertEqual('报告 ');
  });

  it('未知 foo: 保留为普通文本且 *.png 转为 ext:png', () => {
    const res = extractCompletedTokens('*.png foo:bar ', false);
    expect(res.tokens.length).assertEqual(1);
    expect(res.tokens[0].raw).assertEqual('ext:png');
    expect(res.rest).assertEqual('foo:bar ');
  });

  it('upsertFacetToken 保持单 facet 唯一替换并支持 composeFullQuery', () => {
    const t1 = parseSingleToken('size:>10mb')!;
    const t2 = parseSingleToken('dm:7d')!;
    const t3 = parseSingleToken('size:large')!;
    const t4 = parseSingleToken('size:1mb..10mb')!;
    const t5 = parseSingleToken('size:<1mb')!;
    const t6 = parseSingleToken('size:>1gb')!;
    expect(t4.label).assertEqual('大小: 1MB~10MB');
    expect(t5.label).assertEqual('大小: <1MB');
    expect(t6.label).assertEqual('大小: >1GB');
    let list = upsertFacetToken([], t1, 'size');
    list = upsertFacetToken(list, t2, 'dm');
    list = upsertFacetToken(list, t3, 'size');
    expect(list.length).assertEqual(2);
    expect(composeFullQuery(list, '方案')).assertEqual('dm:7d size:large 方案');
  });

  it('窄窗宽度不足时自动折叠为计数胶囊', () => {
    const t1 = parseSingleToken('ext:pdf;docx')!;
    const t2 = parseSingleToken('size:>10mb')!;
    const t3 = parseSingleToken('dm:7d')!;
    expect(shouldCollapseTokens([t1, t2, t3], 240, 120)).assertTrue();
    expect(shouldCollapseTokens([t1], 240, 120)).assertEqual(false);
    expect(shouldCollapseTokens([t1, t2, t3], 800, 120)).assertEqual(false);
  });

  it('检测严格字面前缀、普通词存在性与 Backspace 弹出条件', () => {
    expect(hasStrictLiteralToken("foo 'bar")).assertTrue();
    expect(hasStrictLiteralToken('foo bar')).assertEqual(false);
    expect(hasPlainNameTerm('ext:pdf')).assertEqual(false);
    expect(hasPlainNameTerm('ext:pdf report')).assertTrue();
    expect(shouldPopTokenOnBackspace('', 0, 0, 1)).assertTrue();
    expect(shouldPopTokenOnBackspace('abc', 0, 0, 1)).assertTrue();
    expect(shouldPopTokenOnBackspace('abc', 0, 2, 1)).assertEqual(false);
    expect(shouldPopTokenOnBackspace('abc', 1, 1, 1)).assertEqual(false);
    expect(shouldPopTokenOnBackspace('', 0, 0, 0)).assertEqual(false);
  });
});
