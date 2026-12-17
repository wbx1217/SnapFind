import { describe, it, expect } from '@ohos/hypium';
import { SearchSeqGate } from '../main/ets/domain/SearchSeqGate';
import { SelectionModel } from '../main/ets/domain/SelectionModel';
import { ExcludePolicy, asciiLowerCase } from '../main/ets/domain/ExcludePolicy';

/**
 * 本地单测（Hypium local unit）：直接对纯 domain 规则做回归。
 *
 * 只依赖零平台 API 的 domain 模块，避免测试壳层引入 UI/Kit 依赖。
 * 对应的零设备全量用例在 tools/domain-guard/cases/（`node tools/domain-guard/run.mjs`）。
 */
export default function localUnitTest() {
  describe('SnapFindDomainRegression', () => {
    it('searchGateInvalidateExpiresInflight', 0, () => {
      const gate: SearchSeqGate = new SearchSeqGate();
      const inflight: number = gate.nextSeq();
      const invalidated: number = gate.invalidate();
      expect(invalidated > inflight).assertTrue();
      expect(gate.shouldApply(inflight, false)).assertFalse();
      expect(gate.shouldApply(invalidated, false)).assertTrue();
      const next: number = gate.nextSeq();
      expect(next > invalidated).assertTrue();
      expect(gate.shouldApply(next, false)).assertTrue();
      expect(gate.shouldApply(invalidated, false)).assertFalse();
    });

    it('selectionToggleParentRemovesDescendants', 0, () => {
      const model: SelectionModel = new SelectionModel();
      model.load(['/u', '/u/docs/a'], ['/u/docs']);
      expect(model.isChecked('/u/docs/a')).assertTrue();
      model.toggle('/u', false);
      expect(model.getIncludes().length).assertEqual(0);
      expect(model.getExcludes().length).assertEqual(0);
    });

    it('selectionPreservesNestedReinclude', 0, () => {
      const model: SelectionModel = new SelectionModel();
      model.load(['/u', '/u/docs/a'], ['/u/docs']);
      expect(model.getIncludes().join(',')).assertEqual('/u,/u/docs/a');
      expect(model.getExcludes().join(',')).assertEqual('/u/docs');
      expect(model.isChecked('/u/docs/b')).assertFalse();
    });

    it('excludeAsciiCaseAndRootAncestor', 0, () => {
      // 非 ASCII 不做 Unicode 折叠；ASCII 仍忽略大小写。
      expect(asciiLowerCase('Ärger')).assertEqual('Ärger');
      expect(asciiLowerCase('Node_Modules')).assertEqual('node_modules');
      // 授权根上级段名（Users）会误伤整棵授权范围，必须拒绝。
      expect(ExcludePolicy.checkAddCustom([], [], 'Users', ['storage', 'Users']).ok).assertFalse();
      expect(ExcludePolicy.checkAddCustom([], [], 'mytemp').ok).assertTrue();
    });
  });
}
