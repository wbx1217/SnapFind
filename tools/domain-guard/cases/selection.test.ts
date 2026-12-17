import { SelectionModel } from '../.build/domain/SelectionModel.ts';
import { describe, it, expect } from '../harness.ts';

describe('SelectionModel / 归一化', () => {
  it('勾选父级后只保留父级一条', () => {
    const m = new SelectionModel();
    m.toggle('/u', true);
    m.toggle('/u/docs', true);
    expect(m.getIncludes()).assertArray(['/u']);
  });

  it('先勾子级再勾父级，子级被父级吸收', () => {
    const m = new SelectionModel();
    m.toggle('/u/docs', true);
    m.toggle('/u', true);
    expect(m.getIncludes()).assertArray(['/u']);
  });

  it('前缀相同但不是子目录时不应视为包含关系', () => {
    // '/u/doc' 与 '/u/docs' 共享前缀，但前者不是后者的祖先。
    const m = new SelectionModel();
    m.toggle('/u/docs', true);
    m.toggle('/u/doc', true);
    expect(m.getIncludes()).assertSet(['/u/doc', '/u/docs']);
    expect(m.isChecked('/u/doc')).assertTrue();
  });

  it('全部取消后为空选择', () => {
    const m = new SelectionModel();
    m.toggle('/u', true);
    m.toggle('/u', false);
    expect(m.getIncludes()).assertArray([]);
    expect(m.isEmpty()).assertTrue();
  });
});

describe('SelectionModel / 挖洞（排除子目录）', () => {
  it('父级勾选后排除子目录，只记录一条排除项', () => {
    const m = new SelectionModel();
    m.toggle('/u', true);
    m.toggle('/u/docs', false);
    expect(m.getIncludes()).assertArray(['/u']);
    expect(m.getExcludes()).assertArray(['/u/docs']);
    expect(m.isChecked('/u')).assertTrue();
    expect(m.isChecked('/u/docs')).assertFalse();
  });

  it('被排除的子目录内部再勾选更深的目录，必须生效', () => {
    const m = new SelectionModel();
    m.toggle('/u', true);
    m.toggle('/u/docs', false);      // 排除整个 docs
    m.toggle('/u/docs/a', true);     // 只想把 docs/a 要回来

    expect(m.isChecked('/u/docs/a')).assertTrue();
    expect(m.isChecked('/u/docs/b')).assertFalse();
    expect(m.getIncludes()).assertSet(['/u', '/u/docs/a']);
  });

  it('挖洞后父级显示为半选，而不是全选', () => {
    const m = new SelectionModel();
    m.toggle('/u', true);
    m.toggle('/u/docs', false);
    expect(m.isIndeterminate('/u')).assertFalse();
    expect(m.hasExcludedDescendant('/u')).assertTrue();
    // 被排除的那一层本身应该是半选：它下面还有 include
    expect(m.isIndeterminate('/u/docs')).assertFalse();
  });

  it('挖回来的目录会让被排除的那一层变成半选，且排除项保留', () => {
    const m = new SelectionModel();
    m.toggle('/u', true);
    m.toggle('/u/docs', false);
    m.toggle('/u/docs/a', true);
    expect(m.isIndeterminate('/u/docs')).assertTrue();
    expect(m.getExcludes()).assertArray(['/u/docs']);
  });

  it('把被排除的目录本身重新勾选，等于恢复该子树', () => {
    const m = new SelectionModel();
    m.toggle('/u', true);
    m.toggle('/u/docs', false);
    m.toggle('/u/docs', true);
    expect(m.getExcludes()).assertArray([]);
    expect(m.isChecked('/u/docs')).assertTrue();
  });

  it('无关联的排除项会被清理', () => {
    const m = new SelectionModel();
    m.load(['/u'], ['/other/deep']);
    expect(m.getExcludes()).assertArray([]);
  });

  it('同一路径不能既包含又排除，显式勾选胜出', () => {
    // 旧数据与根展开都会带进这种记录：界面上会同时出现在「已选范围」和「已排除」。
    const m = new SelectionModel();
    m.load(['/u/Desktop'], ['/u/Desktop']);
    expect(m.getIncludes()).assertArray(['/u/Desktop']);
    expect(m.getExcludes()).assertArray([]);
    expect(m.isChecked('/u/Desktop')).assertTrue();
  });
});

describe('SelectionModel / 幂等（dirty 判定的前提）', () => {
  it('勾选再取消，集合回到初始', () => {
    const m = new SelectionModel();
    m.load(['/u'], []);
    m.toggle('/u/docs', false);
    m.toggle('/u/docs', true);
    expect(m.getIncludes()).assertSet(['/u']);
    expect(m.getExcludes()).assertArray([]);
  });

  it('反复勾选同一节点不会累积', () => {
    const m = new SelectionModel();
    m.toggle('/u', true);
    m.toggle('/u', true);
    m.toggle('/u', true);
    expect(m.getIncludes()).assertArray(['/u']);
  });

  it('load 含重复路径时会自动去重', () => {
    const m = new SelectionModel();
    m.load(['/u/Desktop', '/u/Documents', '/u/Desktop'], ['/u/Desktop/tmp', '/u/Desktop/tmp']);
    expect(m.getIncludes()).assertArray(['/u/Desktop', '/u/Documents']);
    expect(m.getExcludes()).assertArray(['/u/Desktop/tmp']);
  });
});

describe('SelectionModel / 名字级排除冲突裁剪与段名提取', () => {
  it('includedSegmentNames 同时提取中间祖先段与末级段（不含授权根自身）', () => {
    const m = new SelectionModel();
    m.load(['/storage/Users/currentUser/Projects/demo/src'], []);
    const segs = m.includedSegmentNames('/storage/Users/currentUser');
    expect(segs).assertSet(['Projects', 'demo', 'src']);
  });

  it('pruneByExcludedNames 剔除末级或中间段命中排除名单的已选路径（忽略大小写）', () => {
    const m = new SelectionModel();
    m.load(
      ['/u/Desktop', '/u/node_modules', '/u/Projects/Node_Modules/pkg'],
      ['/u/Desktop/temp_cache']
    );
    m.pruneByExcludedNames('/u', ['node_modules', 'TEMP_CACHE']);
    expect(m.getIncludes()).assertArray(['/u/Desktop']);
    expect(m.getExcludes()).assertArray([]);
  });
});

describe('SelectionModel / 取消父级必须连带取消整棵子树（P3-14）', () => {
  it('取消根时，被排除目录里重新勾选的更深 include 一并移除', () => {
    const m = new SelectionModel();
    m.load(['/u', '/u/docs/a'], ['/u/docs']);
    m.toggle('/u', false);
    expect(m.getIncludes()).assertArray([]);
    expect(m.getExcludes()).assertArray([]);
    expect(m.isEmpty()).assertTrue();
  });

  it('取消中间父级时，其下重新勾选的子孙被移除，父级之上仍保留排除记录', () => {
    const m = new SelectionModel();
    m.load(['/u', '/u/docs/a'], ['/u/docs']);
    m.toggle('/u/docs', false);
    expect(m.getIncludes()).assertArray(['/u']);
    expect(m.getExcludes()).assertArray(['/u/docs']);
    expect(m.isChecked('/u/docs/a')).assertFalse();
  });
});

describe('SelectionModel / 挖洞回选归一化（P1-06）', () => {
  it('排除祖先之下显式回选更深目录时，回选项与排除项都保留', () => {
    const m = new SelectionModel();
    m.load(['/u', '/u/docs/a/b'], ['/u/docs']);
    expect(m.getIncludes()).assertSet(['/u', '/u/docs/a/b']);
    expect(m.getExcludes()).assertArray(['/u/docs']);
    expect(m.isChecked('/u/docs/a/b')).assertTrue();
    expect(m.isChecked('/u/docs/b')).assertFalse();
  });

  it('回选目录内部更高一层的子孙 include 被吸收，不重复保留', () => {
    const m = new SelectionModel();
    m.load(['/u', '/u/docs/a', '/u/docs/a/b'], ['/u/docs']);
    expect(m.getIncludes()).assertSet(['/u', '/u/docs/a']);
    expect(m.getExcludes()).assertArray(['/u/docs']);
  });

  it('被祖先 exclude 覆盖的更细 exclude 被去重，只保留最浅的一条', () => {
    const m = new SelectionModel();
    m.load(['/u'], ['/u/docs', '/u/docs/a', '/u/docs/b']);
    expect(m.getIncludes()).assertArray(['/u']);
    expect(m.getExcludes()).assertArray(['/u/docs']);
  });
});

describe('SelectionModel / 排除名单仅按 ASCII 忽略大小写（P2-32）', () => {
  it('非 ASCII 目录名不做 Unicode 折叠：ärger 不会误删 Ärger', () => {
    const m = new SelectionModel();
    m.load(['/u/Ärger', '/u/ärger'], []);
    m.pruneByExcludedNames('/u', ['ärger']);
    expect(m.getIncludes()).assertArray(['/u/Ärger']);
  });

  it('ASCII 大小写仍按忽略处理：NODE_MODULES 会删掉 node_modules 段', () => {
    const m = new SelectionModel();
    m.load(['/u/Desktop', '/u/node_modules', '/u/Projects/NODE_MODULES/pkg'], []);
    m.pruneByExcludedNames('/u', ['node_modules']);
    expect(m.getIncludes()).assertArray(['/u/Desktop']);
  });
});
