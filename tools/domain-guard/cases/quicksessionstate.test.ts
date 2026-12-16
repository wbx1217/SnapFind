import {
  QUICK_HEIGHT_ZERO_VP,
  QUICK_REMEMBER_WINDOW_MS,
  QuickSessionState,
  buildHandoffPayload,
  computeWindowHeightVp,
  resolveVisualPhase
} from '../.build/domain/QuickSessionState.ts';
import { describe, it, expect } from '../harness.ts';

describe('QuickSessionState / 会话记忆、动态高度与失焦门禁', () => {
  it('10 秒内因临时收起再唤起保留并全选；超时或已执行打开/移交则清空重置', () => {
    const session = new QuickSessionState();
    session.recordDismiss('light_dismiss', 1000);
    expect(session.decideReinvoke(1000 + QUICK_REMEMBER_WINDOW_MS, true)).assertEqual('keep_and_select');
    expect(session.decideReinvoke(1000 + QUICK_REMEMBER_WINDOW_MS + 1, true)).assertEqual('reset');

    session.recordDismiss('escape', 2000);
    expect(session.decideReinvoke(5000, true)).assertEqual('keep_and_select');
    expect(session.decideReinvoke(5000, false)).assertEqual('reset');

    session.recordDismiss('executed', 3000);
    expect(session.decideReinvoke(3100, true)).assertEqual('reset');

    session.recordDismiss('handoff', 4000);
    expect(session.decideReinvoke(4100, true)).assertEqual('reset');
  });

  it('视觉阶段与窗口高度按零态、空态、1..7 条结果及相似提示精确映射', () => {
    expect(resolveVisualPhase(false, 5)).assertEqual('zero');
    expect(resolveVisualPhase(true, 0)).assertEqual('empty');
    expect(resolveVisualPhase(true, 3)).assertEqual('results');

    const hZero = computeWindowHeightVp('zero', 0, false);
    const hEmpty = computeWindowHeightVp('empty', 0, false);
    const h1 = computeWindowHeightVp('results', 1, false);
    const h7 = computeWindowHeightVp('results', 7, false);
    const h20 = computeWindowHeightVp('results', 20, false);
    const hSim = computeWindowHeightVp('results', 3, true);
    const hNorm = computeWindowHeightVp('results', 3, false);

    expect(hZero).assertEqual(QUICK_HEIGHT_ZERO_VP);
    expect(hEmpty > hZero).assertTrue();
    expect(h7 > h1).assertTrue();
    expect(h20).assertEqual(h7);
    expect(hSim > hNorm).assertTrue();
  });

  it('Light Dismiss 抑制计数配对生效且多余 release 不跌破 0', () => {
    const session = new QuickSessionState();
    expect(session.shouldDismissOnBlur()).assertTrue();
    session.holdDismiss();
    session.holdDismiss();
    expect(session.shouldDismissOnBlur()).assertEqual(false);
    session.releaseDismiss();
    expect(session.shouldDismissOnBlur()).assertEqual(false);
    session.releaseDismiss();
    expect(session.shouldDismissOnBlur()).assertTrue();
    session.releaseDismiss();
    expect(session.shouldDismissOnBlur()).assertTrue();
  });

  it('主窗移交载荷深拷贝胶囊，后续清空浮窗不污染移交数据', () => {
    const tokens = [{ id: '1', facet: 'ext' as const, raw: 'ext:pdf', label: '后缀: pdf' }];
    const payload = buildHandoffPayload('报告', tokens, 0xFFFFFFFF);
    tokens.length = 0;
    expect(payload.rawQuery).assertEqual('报告');
    expect(payload.tokens.length).assertEqual(1);
    expect(payload.tokens[0].label).assertEqual('后缀: pdf');
  });
});
