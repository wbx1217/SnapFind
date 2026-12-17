import {
  emptyMultiSelect,
  reconcileMultiSelect,
  selectMultiRange,
  selectSinglePath,
  toggleMultiSelectPath
} from '../.build/domain/MultiSelectModel.ts';
import { describe, it, expect } from '../harness.ts';

describe('MultiSelectModel / 列表多选模型', () => {
  it('支持单击、Ctrl 切换与最后一项保底', () => {
    let s = selectSinglePath('/a');
    expect(s.paths.join(',')).assertEqual('/a');

    s = toggleMultiSelectPath(s, '/b');
    expect(s.paths.join(',')).assertEqual('/a,/b');
    expect(s.anchorPath).assertEqual('/b');

    s = toggleMultiSelectPath(s, '/a');
    expect(s.paths.join(',')).assertEqual('/b');

    // 最后一项不取消选中
    s = toggleMultiSelectPath(s, '/b');
    expect(s.paths.join(',')).assertEqual('/b');
  });

  it('支持 Shift 连续区间选择并保持锚点不变', () => {
    const list = ['/a', '/b', '/c', '/d', '/e'];
    let s = selectSinglePath('/b');
    s = selectMultiRange(s, list, '/d');
    expect(s.paths.join(',')).assertEqual('/b,/c,/d');
    expect(s.anchorPath).assertEqual('/b');

    // 继续反向 Shift 扩展到 /a
    s = selectMultiRange(s, list, '/a');
    expect(s.paths.join(',')).assertEqual('/a,/b');
    expect(s.anchorPath).assertEqual('/b');
  });

  it('列表更新后自动剔除已消失路径并在全空时回退主选中项', () => {
    const s = { paths: ['/a', '/c', '/x'], anchorPath: '/x' };
    const r1 = reconcileMultiSelect(s, ['/a', '/b', '/c'], '/a');
    expect(r1.paths.join(',')).assertEqual('/a,/c');
    expect(r1.anchorPath).assertEqual('/c');

    const r2 = reconcileMultiSelect(emptyMultiSelect(), ['/b', '/c'], '/b');
    expect(r2.paths.join(',')).assertEqual('/b');
  });
});
