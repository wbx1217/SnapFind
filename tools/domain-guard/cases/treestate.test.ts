import { SelectionModel } from '../.build/domain/SelectionModel.ts';
import {
  rowState, STATE_CHECKED, STATE_PARTIAL, STATE_EMPTY,
} from '../.build/domain/TreeState.ts';
import { describe, it, expect } from '../harness.ts';

describe('rowState / 行的三态', () => {
  it('名字被排除时一律显示未勾选，即使路径在包含集合里', () => {
    const m = new SelectionModel();
    m.load(['/u'], []);
    expect(rowState(m, '/u/node_modules', true)).assertEqual(STATE_EMPTY);
  });

  it('在包含范围内且无排除 → 全选', () => {
    const m = new SelectionModel();
    m.load(['/u'], []);
    expect(rowState(m, '/u', false)).assertEqual(STATE_CHECKED);
    expect(rowState(m, '/u/docs', false)).assertEqual(STATE_CHECKED);
  });

  it('在包含范围内但子孙被排除 → 半选（父级不能显示全选）', () => {
    const m = new SelectionModel();
    m.load(['/u'], ['/u/docs']);
    expect(rowState(m, '/u', false)).assertEqual(STATE_PARTIAL);
  });

  it('被排除的那一层显示未勾选', () => {
    const m = new SelectionModel();
    m.load(['/u'], ['/u/docs']);
    expect(rowState(m, '/u/docs', false)).assertEqual(STATE_EMPTY);
  });

  it('被排除的层内部有挖回来的项 → 该层转半选', () => {
    const m = new SelectionModel();
    m.load(['/u'], ['/u/docs']);
    m.toggle('/u/docs/a', true);
    expect(rowState(m, '/u/docs', false)).assertEqual(STATE_PARTIAL);
    expect(rowState(m, '/u/docs/a', false)).assertEqual(STATE_CHECKED);
    expect(rowState(m, '/u/docs/b', false)).assertEqual(STATE_EMPTY);
  });

  it('自身未勾选但子孙有 → 半选', () => {
    const m = new SelectionModel();
    m.toggle('/u/docs/a', true);
    expect(rowState(m, '/u/docs', false)).assertEqual(STATE_PARTIAL);
    expect(rowState(m, '/u', false)).assertEqual(STATE_PARTIAL);
  });

  it('完全无关的目录 → 未勾选', () => {
    const m = new SelectionModel();
    m.load(['/u'], []);
    expect(rowState(m, '/other', false)).assertEqual(STATE_EMPTY);
  });

  it('blocked 的优先级高于半选', () => {
    // 名字被排除的目录，即便内部有勾选项，也显示未勾选而不是半选。
    const m = new SelectionModel();
    m.toggle('/u/node_modules/x', true);
    expect(rowState(m, '/u/node_modules', true)).assertEqual(STATE_EMPTY);
  });
});
