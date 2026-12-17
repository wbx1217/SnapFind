import { describe, it, expect } from '@ohos/hypium';
import { SearchSeqGate } from '../../../main/ets/domain/SearchSeqGate';
import { ExcludePolicy } from '../../../main/ets/domain/ExcludePolicy';

/**
 * 设备侧冒烟用例：先覆盖纯 domain 回归（无 Kit 副作用）。
 * 真正的 2in1 交互（焦点/IME/托盘/热键/回收站）仍需按 `.agents/skills/verify-snapfind` 人工验收。
 */
export default function abilityTest() {
  describe('SnapFindDomainSmokeTest', () => {
    it('seqGateInvalidateExpiresInflight', 0, () => {
      const gate: SearchSeqGate = new SearchSeqGate();
      const s1: number = gate.nextSeq();
      const invalidated: number = gate.invalidate();
      expect(invalidated > s1).assertTrue();
      expect(gate.shouldApply(s1, false)).assertFalse();
      expect(gate.shouldApply(invalidated, false)).assertTrue();
    });

    it('excludePolicyAsciiCaseAndLimits', 0, () => {
      // ASCII 忽略大小写；非 ASCII 不做 Unicode 折叠（与 Rust eq_ignore_ascii_case 一致）。
      expect(ExcludePolicy.blockSource('NODE_MODULES', [], [])).assertEqual('default');
      expect(ExcludePolicy.blockSource('Ärger', [], ['ärger'])).assertEqual('');
      expect(ExcludePolicy.checkAddCustom([], [], 'Users', ['storage', 'Users']).ok).assertFalse();
      expect(ExcludePolicy.checkAddCustom([], [], 'mytemp').ok).assertTrue();
    });
  });
}
