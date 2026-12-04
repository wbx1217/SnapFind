/**
 * 默认排除名单。
 *
 * 分两档：
 * - 默认排除（依赖、系统/回收站）：文件数极多或系统管理，搜到也用不上；
 * - 默认不排除（构建产物）：用户确实可能需要翻编译输出，交给用户自己开。
 *
 * 每条都可在界面上单独开关，用户改动只记录"被关掉的默认项"，
 * 这样后续版本往名单里加新项时，新项会自动按 defaultEnabled 生效。
 */

export const EXCLUDE_GROUP_DEPENDENCY: string = 'dependency';
export const EXCLUDE_GROUP_SYSTEM: string = 'system';
export const EXCLUDE_GROUP_ARTIFACT: string = 'artifact';

export interface ExcludeGroup {
  id: string;
  label: string;
  hint: string;
}

export const EXCLUDE_GROUPS: ExcludeGroup[] = [
  {
    id: EXCLUDE_GROUP_DEPENDENCY,
    label: '依赖与包缓存',
    hint: '包管理器生成，文件极多且很少直接使用',
  },
  {
    id: EXCLUDE_GROUP_SYSTEM,
    label: '系统与回收站',
    hint: '系统托管，搜到也无法直接打开',
  },
  {
    id: EXCLUDE_GROUP_ARTIFACT,
    label: '构建产物',
    hint: '编译输出目录，需要翻产物时再打开',
  },
];

export interface DefaultExclude {
  name: string;
  group: string;
  defaultEnabled: boolean;
  note: string;
}

export const DEFAULT_EXCLUDES: DefaultExclude[] = [
  // —— 依赖与包缓存 ——
  { name: 'node_modules', group: EXCLUDE_GROUP_DEPENDENCY, defaultEnabled: true, note: 'npm / yarn / pnpm' },
  { name: 'bower_components', group: EXCLUDE_GROUP_DEPENDENCY, defaultEnabled: true, note: 'Bower' },
  { name: 'jspm_packages', group: EXCLUDE_GROUP_DEPENDENCY, defaultEnabled: true, note: 'JSPM' },
  { name: 'oh_modules', group: EXCLUDE_GROUP_DEPENDENCY, defaultEnabled: true, note: '鸿蒙 ohpm' },
  { name: 'Pods', group: EXCLUDE_GROUP_DEPENDENCY, defaultEnabled: true, note: 'CocoaPods' },
  { name: 'vendor', group: EXCLUDE_GROUP_DEPENDENCY, defaultEnabled: true, note: 'Composer / Go' },
  { name: '__pycache__', group: EXCLUDE_GROUP_DEPENDENCY, defaultEnabled: true, note: 'Python 字节码' },
  { name: 'venv', group: EXCLUDE_GROUP_DEPENDENCY, defaultEnabled: true, note: 'Python 虚拟环境' },

  // —— 系统与回收站 ——
  { name: 'Trash', group: EXCLUDE_GROUP_SYSTEM, defaultEnabled: true, note: '回收站' },
  { name: 'Recent', group: EXCLUDE_GROUP_SYSTEM, defaultEnabled: true, note: '最近使用' },
  { name: 'appdata', group: EXCLUDE_GROUP_SYSTEM, defaultEnabled: true, note: '应用私有数据' },

  // —— 构建产物（默认不排除）——
  { name: 'build', group: EXCLUDE_GROUP_ARTIFACT, defaultEnabled: false, note: '通用构建输出' },
  { name: 'dist', group: EXCLUDE_GROUP_ARTIFACT, defaultEnabled: false, note: '打包产物' },
  { name: 'out', group: EXCLUDE_GROUP_ARTIFACT, defaultEnabled: false, note: 'IDE 输出' },
  { name: 'target', group: EXCLUDE_GROUP_ARTIFACT, defaultEnabled: false, note: 'Rust / Maven' },
  { name: 'bin', group: EXCLUDE_GROUP_ARTIFACT, defaultEnabled: false, note: '可执行输出' },
  { name: 'obj', group: EXCLUDE_GROUP_ARTIFACT, defaultEnabled: false, note: '编译中间件' },
  { name: 'coverage', group: EXCLUDE_GROUP_ARTIFACT, defaultEnabled: false, note: '测试覆盖率' },
];
