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
    expect(SimilarListModel.nextStateOnToggle('hidden')).assertEqual('hidden');
  });
});

describe('SimilarListModel / auto_fallback 与拉取结果状态机（P3-03）', () => {
  it('仅 collapsed / expanded 的头部可交互，auto_fallback 是只读提示', () => {
    expect(SimilarListModel.isHeaderInteractive('collapsed')).assertTrue();
    expect(SimilarListModel.isHeaderInteractive('expanded')).assertTrue();
    expect(SimilarListModel.isHeaderInteractive('auto_fallback')).assertFalse();
    expect(SimilarListModel.isHeaderInteractive('hidden')).assertFalse();
  });

  it('resolveAfterFetch：有命中才进入 expanded / auto_fallback；0 命中不得停留展开态', () => {
    expect(SimilarListModel.resolveAfterFetch(false, 3)).assertEqual('expanded');
    expect(SimilarListModel.resolveAfterFetch(true, 3)).assertEqual('auto_fallback');
    // fetchSimilarHits(false) 返回 0 条：回落 collapsed，而不是空展开
    expect(SimilarListModel.resolveAfterFetch(false, 0)).assertEqual('collapsed');
    // auto_fallback 且 0 命中：直接隐藏，不渲染 0 条兜底头
    expect(SimilarListModel.resolveAfterFetch(true, 0)).assertEqual('hidden');
  });

  it('显式 similarCount=0 时不展示相似行；expanded 的 totalRows 不把 0 条算成展开', () => {
    expect(SimilarListModel.showsSimilarHits('expanded', 0)).assertEqual(false);
    expect(SimilarListModel.showsSimilarHits('auto_fallback', 0)).assertEqual(false);
    expect(SimilarListModel.totalRows({ primaryCount: 0, similarCount: 0, state: 'auto_fallback' })).assertEqual(1);
    expect(SimilarListModel.resolveRow(1, { primaryCount: 0, similarCount: 0, state: 'auto_fallback' })).assertEqual(null);
  });

  it('resolveAfterPrimary：主结果 0 走乐观 auto_fallback 占位；用户新查询收敛旧展开态；后台刷新保留展开', () => {
    expect(SimilarListModel.resolveAfterPrimary('expanded', false, 3, true)).assertEqual('hidden');
    expect(SimilarListModel.resolveAfterPrimary('expanded', true, 0, true)).assertEqual('auto_fallback');
    expect(SimilarListModel.resolveAfterPrimary('expanded', true, 0, false)).assertEqual('auto_fallback');
    // 用户发起新主查询：旧的 expanded 必须折叠，防止旧相似选中残留（P1-08）
    expect(SimilarListModel.resolveAfterPrimary('expanded', true, 5, true)).assertEqual('collapsed');
    expect(SimilarListModel.resolveAfterPrimary('auto_fallback', true, 5, true)).assertEqual('collapsed');
    // 被动刷新（扫描增量等）不打断用户正在看的相似结果
    expect(SimilarListModel.resolveAfterPrimary('expanded', true, 5, false)).assertEqual('expanded');
    expect(SimilarListModel.resolveAfterPrimary('collapsed', true, 5, false)).assertEqual('collapsed');
    expect(SimilarListModel.resolveAfterPrimary('auto_fallback', true, 5, false)).assertEqual('collapsed');
  });
});
