import { sameSelection } from '../.build/domain/SelectionDiff.ts';
import { describe, it, expect } from '../harness.ts';

function values(
  includes: string[], excludes: string[], custom: string[], disabled: string[]
) {
  return {
    includes,
    excludes,
    customExcludeNames: custom,
    disabledDefaults: disabled,
  };
}

describe('sameSelection / 脏判定的语义', () => {
  it('四组内容一致但顺序不同，不算修改', () => {
    const base = values(['/a', '/b'], ['/a/x'], ['temp'], ['build']);
    const now = values(['/b', '/a'], ['/a/x'], ['temp'], ['build']);
    expect(sameSelection(now, base)).assertTrue();
  });

  it('勾选目录变化算修改', () => {
    const base = values(['/a'], [], [], []);
    const now = values(['/a', '/b'], [], [], []);
    expect(sameSelection(now, base)).assertFalse();
  });

  it('排除子目录变化算修改', () => {
    const base = values(['/a'], [], [], []);
    const now = values(['/a'], ['/a/docs'], [], []);
    expect(sameSelection(now, base)).assertFalse();
  });

  it('自定义排除项变化算修改', () => {
    const base = values(['/a'], [], [], []);
    const now = values(['/a'], [], ['mytemp'], []);
    expect(sameSelection(now, base)).assertFalse();
  });

  it('默认项开关变化算修改', () => {
    const base = values(['/a'], [], [], []);
    const now = values(['/a'], [], [], ['node_modules']);
    expect(sameSelection(now, base)).assertFalse();
  });

  it('勾了又取消后与基线一致，不算修改', () => {
    const base = values(['/a'], [], [], []);
    const now = values(['/a'], [], [], []);
    expect(sameSelection(now, base)).assertTrue();
  });

  it('开关关了又开回来，不算修改', () => {
    const base = values([], [], [], []);
    const now = values([], [], [], []);
    expect(sameSelection(now, base)).assertTrue();
  });

  it('空选择与空基线一致', () => {
    expect(sameSelection(values([], [], [], []), values([], [], [], []))).assertTrue();
  });

  it('重复元素不造成差异', () => {
    const base = values(['/a'], [], [], []);
    const now = values(['/a', '/a'], [], [], []);
    expect(sameSelection(now, base)).assertTrue();
  });
});
