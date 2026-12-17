import { SearchSeqGate } from '../.build/domain/SearchSeqGate.ts';
import { describe, it, expect } from '../harness.ts';

describe('SearchSeqGate / Stale-while-revalidate 序号门禁', () => {
  it('丢弃乱序旧序号响应与被取消响应', () => {
    const gate = new SearchSeqGate();
    const s1 = gate.nextSeq();
    const s2 = gate.nextSeq();
    expect(gate.shouldApply(s1, false)).assertEqual(false);
    expect(gate.shouldApply(s2, true)).assertEqual(false);
    expect(gate.shouldApply(s2, false)).assertTrue();
  });

  it('主窗与快搜双实例共享全局单调序号，避免新窗口首次搜索被取消', () => {
    const mainGate = new SearchSeqGate();
    const m1 = mainGate.nextSeq();
    const m2 = mainGate.nextSeq();
    const quickGate = new SearchSeqGate();
    const q1 = quickGate.nextSeq();
    expect(q1 > m2).assertTrue();
    expect(mainGate.shouldApply(m2, false)).assertTrue();
    expect(quickGate.shouldApply(q1, false)).assertTrue();
    expect(m2 > m1).assertTrue();
  });
});
