import {
  ExcludePolicy, BLOCK_SOURCE_CUSTOM, BLOCK_SOURCE_DEFAULT, BLOCK_SOURCE_SYSTEM,
  MAX_EXCLUDE_NAMES, MAX_EXCLUDE_NAME_BYTES, asciiLowerCase, utf8ByteLength,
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

describe('ExcludePolicy / ASCII 大小写语义（与 Rust eq_ignore_ascii_case 对齐）', () => {
  it('asciiLowerCase 只折叠 A-Z，不折叠非 ASCII 字母', () => {
    expect(asciiLowerCase('NODE_modules')).assertEqual('node_modules');
    expect(asciiLowerCase('Ärger')).assertEqual('Ärger');
    expect(asciiLowerCase('ärger')).assertEqual('ärger');
    expect(asciiLowerCase('ABC-xyz-ÄÖÜ')).assertEqual('abc-xyz-ÄÖÜ');
    expect(asciiLowerCase('')).assertEqual('');
  });

  it('非 ASCII 名字不因 Unicode 折叠被误判为同名', () => {
    expect(ExcludePolicy.containsName(['ärger'], 'Ärger')).assertFalse();
    expect(ExcludePolicy.containsName(['Ärger'], 'ärger')).assertFalse();
    expect(ExcludePolicy.blockSource('Ärger', [], ['ärger'])).assertEqual('');
    expect(ExcludePolicy.blockSource('ärger', [], ['Ärger'])).assertEqual('');
    expect(ExcludePolicy.effectiveNames([], ['ärger']).includes('Ärger')).assertFalse();
    expect(ExcludePolicy.effectiveNames([], ['ärger']).includes('ärger')).assertTrue();
  });

  it('默认项与自定义项按 ASCII 忽略大小写匹配', () => {
    expect(ExcludePolicy.blockSource('NODE_MODULES', [], [])).assertEqual(BLOCK_SOURCE_DEFAULT);
    expect(ExcludePolicy.blockSource('pods', [], [])).assertEqual(BLOCK_SOURCE_DEFAULT);
    expect(ExcludePolicy.containsName(['Node_Modules'], 'node_modules')).assertTrue();
    expect(ExcludePolicy.containsName(['Node_Modules'], 'NODE_MODULES')).assertTrue();
    expect(ExcludePolicy.containsName(['Ärger'], 'ÄRGER')).assertTrue();
  });
});

describe('ExcludePolicy / UTF-8 字节长度与名单上限', () => {
  it('utf8ByteLength 覆盖 1/2/3/4 字节字符与代理对', () => {
    expect(utf8ByteLength('abc')).assertEqual(3);
    expect(utf8ByteLength('é')).assertEqual(2);
    expect(utf8ByteLength('中')).assertEqual(3);
    expect(utf8ByteLength('😀')).assertEqual(4);
    expect(utf8ByteLength('aé中😀')).assertEqual(1 + 2 + 3 + 4);
    expect(utf8ByteLength('')).assertEqual(0);
    expect(MAX_EXCLUDE_NAME_BYTES).assertEqual(512);
    expect(MAX_EXCLUDE_NAMES).assertEqual(1024);
  });

  it('单项超过 512 UTF-8 字节被拒绝，恰好 512 字节可通过', () => {
    const okName = 'é'.repeat(256); // 512 字节
    const tooLong = 'é'.repeat(257); // 514 字节
    expect(utf8ByteLength(okName)).assertEqual(512);
    expect(utf8ByteLength(tooLong)).assertEqual(514);
    expect(ExcludePolicy.checkAddCustom([], [], tooLong).ok).assertFalse();
    expect(ExcludePolicy.checkAddCustom([], [], okName).ok).assertTrue();
  });

  it('授权根上级目录段名（如 Users）被拒绝，且仅 ASCII 忽略大小写', () => {
    const ancestors = ExcludePolicy.ancestorSegmentsOf('/storage/Users/currentUser');
    expect(ancestors).assertArray(['storage', 'Users']);
    expect(ExcludePolicy.ancestorSegmentsOf('/u')).assertArray([]);
    expect(ExcludePolicy.isRootAncestorName('Users', ancestors)).assertTrue();
    expect(ExcludePolicy.isRootAncestorName('users', ancestors)).assertTrue();
    expect(ExcludePolicy.isRootAncestorName('currentUser', ancestors)).assertFalse();
    expect(ExcludePolicy.checkAddCustom([], [], 'Users', ancestors).ok).assertFalse();
    expect(ExcludePolicy.checkAddCustom([], [], 'users', ancestors).ok).assertFalse();
    expect(ExcludePolicy.checkAddCustom([], [], 'Ärger', ['ärger']).ok).assertTrue();
  });

  it('生效名单总量达到 1024 项后拒绝继续添加', () => {
    const base = ExcludePolicy.effectiveNames([], []).length;
    const fill: string[] = [];
    for (let i = 0; i < MAX_EXCLUDE_NAMES - base - 1; i++) {
      fill.push(`x${i}`);
    }
    expect(ExcludePolicy.checkAddCustom(fill, [], 'newone').ok).assertTrue();
    fill.push('newone');
    const rejected = ExcludePolicy.checkAddCustom(fill, [], 'another');
    expect(rejected.ok).assertFalse();
    expect(rejected.reason.length > 0).assertTrue();
  });
});

describe('ExcludePolicy / 保存前整表校验与旧数据清理', () => {
  const ROOT = '/storage/Users/currentUser';

  it('validateCustomNames 拒绝空名、超长、根上级段、重复与超总量', () => {
    expect(ExcludePolicy.validateCustomNames([''], [], ROOT).ok).assertFalse();
    expect(ExcludePolicy.validateCustomNames(['é'.repeat(257)], [], ROOT).ok).assertFalse();
    expect(ExcludePolicy.validateCustomNames(['Users'], [], ROOT).ok).assertFalse();
    expect(ExcludePolicy.validateCustomNames(['Temp', 'temp'], [], ROOT).ok).assertFalse();
    expect(ExcludePolicy.validateCustomNames(['Temp', 'temp'], [], ROOT).reason.includes('重复')).assertTrue();
    expect(ExcludePolicy.validateCustomNames(['mytemp', 'build'], [], ROOT).ok).assertTrue();

    const base = ExcludePolicy.effectiveNames([], []).length;
    const over: string[] = [];
    for (let i = 0; i < MAX_EXCLUDE_NAMES - base + 1; i++) {
      over.push(`y${i}`);
    }
    expect(ExcludePolicy.validateCustomNames(over, [], ROOT).ok).assertFalse();
  });

  it('sanitizeCustomNames 丢弃历史非法项并保持有效项原顺序', () => {
    const cleaned = ExcludePolicy.sanitizeCustomNames(
      ['', 'ok', 'Users', 'ok2', 'OK', 'é'.repeat(257), '  spaced  ', 'ok3'],
      ROOT,
      []
    );
    expect(cleaned).assertArray(['ok', 'ok2', 'spaced', 'ok3']);
  });

});
