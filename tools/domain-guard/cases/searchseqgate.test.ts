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
});
