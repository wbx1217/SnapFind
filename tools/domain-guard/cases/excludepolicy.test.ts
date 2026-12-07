import {
  ExcludePolicy, BLOCK_SOURCE_CUSTOM, BLOCK_SOURCE_DEFAULT, BLOCK_SOURCE_SYSTEM,
} from '../.build/domain/ExcludePolicy.ts';
import { describe, it, expect } from '../harness.ts';

describe('ExcludePolicy / 生效名单', () => {
  it('默认开启项出现在生效名单中', () => {
    const names = ExcludePolicy.effectiveNames([], []);
    expect(names.includes('node_modules')).assertTrue();
    expect(names.includes('oh_modules')).assertTrue();
  });

  it('系统与回收站始终默认排除，且不受 disabledDefaults 影响', () => {
    const names = ExcludePolicy.effectiveNames(['Trash', 'Recent'], []);
    expect(names.includes('Trash')).assertTrue();
    expect(names.includes('Recent')).assertTrue();
    expect(names.includes('appdata')).assertTrue();
    expect(ExcludePolicy.blockSource('Trash', [], [])).assertEqual(BLOCK_SOURCE_SYSTEM);
  });

  it('构建产物默认不排除，且允许用户自定义添加', () => {
    const names = ExcludePolicy.effectiveNames([], []);
    expect(names.includes('build')).assertFalse();
    expect(names.includes('dist')).assertFalse();
    expect(ExcludePolicy.checkAddCustom([], [], 'build').ok).assertTrue();
  });

  it('关掉某个默认项后它被移除', () => {
    const names = ExcludePolicy.effectiveNames(['node_modules'], []);
    expect(names.includes('node_modules')).assertFalse();
    expect(names.includes('oh_modules')).assertTrue();
  });

  it('自定义项会合并进来', () => {
    const names = ExcludePolicy.effectiveNames([], ['mytemp']);
    expect(names.includes('mytemp')).assertTrue();
  });

  it('自定义项与默认项重名时只保留一份（忽略大小写）', () => {
    const names = ExcludePolicy.effectiveNames([], ['Node_Modules']);
    const hits = names.filter((name) => name.toLowerCase() === 'node_modules');
    expect(hits.length).assertEqual(1);
  });

  it('默认开关判定忽略大小写', () => {
    expect(ExcludePolicy.isDefaultEnabled('Node_Modules', [])).assertTrue();
    expect(ExcludePolicy.isDefaultEnabled('node_modules', ['NODE_MODULES'])).assertFalse();
  });
});

describe('ExcludePolicy / 冲突判定', () => {
  it('默认项被识别为默认来源', () => {
    expect(ExcludePolicy.blockSource('node_modules', [], [])).assertEqual(BLOCK_SOURCE_DEFAULT);
  });

  it('自定义项被识别为自定义来源', () => {
    expect(ExcludePolicy.blockSource('mytemp', [], ['mytemp'])).assertEqual(BLOCK_SOURCE_CUSTOM);
  });

  it('未被任何名单命中时返回空串', () => {
    expect(ExcludePolicy.blockSource('docs', [], [])).assertEqual('');
  });

  it('关掉的默认项不再阻挡同名目录', () => {
    expect(ExcludePolicy.blockSource('node_modules', ['node_modules'], [])).assertEqual('');
  });
});

describe('ExcludePolicy / 新增自定义项校验', () => {
  it('空输入被拒绝', () => {
    expect(ExcludePolicy.checkAddCustom([], [], '   ').ok).assertFalse();
  });

  it('重复项被拒绝', () => {
    const r = ExcludePolicy.checkAddCustom(['mytemp'], [], 'mytemp');
    expect(r.ok).assertFalse();
    expect(r.reason.length > 0).assertTrue();
  });

  it('与默认项重名被拒绝，引导用户去用开关', () => {
    expect(ExcludePolicy.checkAddCustom([], [], 'node_modules').ok).assertFalse();
  });

  it('与已勾选目录同名被拒绝', () => {
    const r = ExcludePolicy.checkAddCustom([], ['文档'], '文档');
    expect(r.ok).assertFalse();
  });

  it('正常名称通过校验', () => {
    expect(ExcludePolicy.checkAddCustom([], ['文档'], 'mytemp').ok).assertTrue();
  });

  it('首尾空格被裁剪后再判定重复', () => {
    expect(ExcludePolicy.checkAddCustom(['mytemp'], [], '  mytemp  ').ok).assertFalse();
  });

  it('包含路径分隔符被拒绝', () => {
    expect(ExcludePolicy.checkAddCustom([], [], 'Documents/temp').ok).assertFalse();
    expect(ExcludePolicy.checkAddCustom([], [], 'a\\b').ok).assertFalse();
  });

  it('包含通配符被拒绝', () => {
    expect(ExcludePolicy.checkAddCustom([], [], '*.log').ok).assertFalse();
    expect(ExcludePolicy.checkAddCustom([], [], 'temp?').ok).assertFalse();
  });

  it('以点开头的隐藏目录被拒绝', () => {
    expect(ExcludePolicy.checkAddCustom([], [], '.git').ok).assertFalse();
  });
});
