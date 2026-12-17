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

describe('SearchSeqGate / 本地失效推进门禁（P2-03）', () => {
  it('invalidate 让所有在途响应立即过期，且不改变「未发出请求」的语义', () => {
    const gate = new SearchSeqGate();
    const inflight = gate.nextSeq();
    const invalidated = gate.invalidate();
    expect(invalidated > inflight).assertTrue();
    expect(gate.currentSeq()).assertEqual(invalidated);
    // 在途旧响应即使在 invalidate 之后返回，也不能回填已清空/已删除的数据
    expect(gate.shouldApply(inflight, false)).assertEqual(false);
    expect(gate.shouldApply(invalidated, false)).assertTrue();

    const next = gate.nextSeq();
    expect(next > invalidated).assertTrue();
    expect(gate.shouldApply(next, false)).assertTrue();
    expect(gate.shouldApply(invalidated, false)).assertEqual(false);
  });

  it('invalidate 不影响其他窗口自己的最新请求', () => {
    const mainGate = new SearchSeqGate();
    const quickGate = new SearchSeqGate();
    const mainSeq = mainGate.nextSeq();
    const quickSeq = quickGate.nextSeq();
    // 主窗本地清空推进自己的门禁；快搜自己的在途请求仍可应用
    mainGate.invalidate();
    expect(mainGate.shouldApply(mainSeq, false)).assertEqual(false);
    expect(quickGate.shouldApply(quickSeq, false)).assertTrue();
  });
});
