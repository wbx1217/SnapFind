import {
  QUICK_HEIGHT_ZERO_VP,
  QUICK_MAX_HEIGHT_VP,
  QUICK_REMEMBER_WINDOW_MS,
  QUICK_WINDOW_WIDTH_VP,
  QuickSessionState,
  buildHandoffPayload,
  clampQuickHeightVp,
  computeQuickMaxHeightVp,
  computeQuickTopVp,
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

describe('QuickSessionState / 小屏高度上限与多屏定位（P2-16 / P3-15）', () => {
  it('浮窗宽度常量为 560vp，零态单行高度 56vp', () => {
    expect(QUICK_WINDOW_WIDTH_VP).assertEqual(560);
    expect(QUICK_HEIGHT_ZERO_VP).assertEqual(56);
    expect(QUICK_MAX_HEIGHT_VP).assertEqual(640);
  });

  it('顶部定位随显示高度变化并保留最小安全距离', () => {
    expect(computeQuickTopVp(900)).assertEqual(180);
    expect(computeQuickTopVp(1200)).assertEqual(240);
    expect(computeQuickTopVp(100)).assertEqual(48);
    expect(computeQuickTopVp(0)).assertEqual(180);
  });

  it('最大高度同时受 640vp 与显示高度 72% 约束（1366×768@150% 小屏不溢出）', () => {
    expect(computeQuickMaxHeightVp(900)).assertEqual(640);
    expect(computeQuickMaxHeightVp(1200)).assertEqual(640);
    // 768/1.5 = 512vp 可用高度 → floor(512*0.72) = 368
    expect(computeQuickMaxHeightVp(512)).assertEqual(368);
    expect(computeQuickMaxHeightVp(100)).assertEqual(72);
    expect(computeQuickMaxHeightVp(0)).assertEqual(640);
  });

  it('computeWindowHeightVp 不超过传入 maxHeightVp，clampQuickHeightVp 夹在 [56, max]', () => {
    const smallMax = 368;
    expect(computeWindowHeightVp('results', 7, false, smallMax)).assertEqual(smallMax);
    expect(computeWindowHeightVp('results', 7, true, smallMax)).assertEqual(smallMax);
    expect(computeWindowHeightVp('results', 1, false, smallMax) < smallMax).assertTrue();
    expect(computeWindowHeightVp('empty', 0, false, 100)).assertEqual(100);
    expect(computeWindowHeightVp('zero', 5, false, 100)).assertEqual(56);
    expect(clampQuickHeightVp(999, 368)).assertEqual(368);
    expect(clampQuickHeightVp(10, 368)).assertEqual(56);
    expect(clampQuickHeightVp(Number.NaN, 368)).assertEqual(56);
    expect(clampQuickHeightVp(200.4, 368)).assertEqual(200);
    expect(clampQuickHeightVp(200, 10)).assertEqual(56);
  });

  it('尚未发生过收起时输入内容不被全选覆盖；首次唤起仍尊重「无输入则 reset」', () => {
    const session = new QuickSessionState();
    expect(session.decideReinvoke(5000, true)).assertEqual('keep');
    expect(session.decideReinvoke(5000, false)).assertEqual('reset');
  });
});
