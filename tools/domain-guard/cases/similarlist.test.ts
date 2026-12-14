import { SimilarListModel } from '../.build/domain/SimilarListModel.ts';
import { describe, it, expect } from '../harness.ts';

describe('SimilarListModel / 状态流转与虚拟行映射', () => {
  it('collapsed 态仅增加 1 行折叠头，expanded 态展开相似命中', () => {
    const collapsed = { primaryCount: 3, similarCount: 5, state: 'collapsed' as const };
    expect(SimilarListModel.totalRows(collapsed)).assertEqual(4);
    expect(SimilarListModel.isHeaderRow(3, collapsed)).assertTrue();
    expect(SimilarListModel.resolveRow(2, collapsed)?.kind).assertEqual('primary');
    expect(SimilarListModel.resolveRow(3, collapsed)?.kind).assertEqual('header');

    const expanded = { primaryCount: 3, similarCount: 5, state: 'expanded' as const };
    expect(SimilarListModel.totalRows(expanded)).assertEqual(9);
    const sim0 = SimilarListModel.resolveRow(4, expanded);
    expect(sim0?.kind).assertEqual('similar');
    if (sim0 && sim0.kind === 'similar') {
      expect(sim0.index).assertEqual(0);
    }
  });

  it('strictLiteral 模式禁止提供相似结果', () => {
    expect(SimilarListModel.canOfferSimilar('report', true)).assertEqual(false);
    expect(SimilarListModel.canOfferSimilar('report', false)).assertTrue();
    expect(SimilarListModel.canOfferSimilar('   ', false)).assertEqual(false);
  });

  it('nextStateOnToggle 在 collapsed 与 expanded 间切换', () => {
    expect(SimilarListModel.nextStateOnToggle('collapsed')).assertEqual('expanded');
    expect(SimilarListModel.nextStateOnToggle('expanded')).assertEqual('collapsed');
    expect(SimilarListModel.nextStateOnToggle('auto_fallback')).assertEqual('auto_fallback');
  });
});
