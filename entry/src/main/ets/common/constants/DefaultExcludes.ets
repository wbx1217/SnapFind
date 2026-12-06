/**
 * 默认排除名单：
 * - `SYSTEM_ALWAYS_EXCLUDES`：系统与回收站目录，始终在底层默认排除，不在界面暴露开关；
 * - `DEFAULT_EXCLUDES`：依赖与包缓存目录，默认排除且支持用户在界面上按需开关；
 * - 构建产物（build/dist/target 等）不再内置排除，也不在界面展示，用户有需要可在自定义排除中添加。
 */

export const EXCLUDE_GROUP_DEPENDENCY: string = 'dependency';

/** 始终默认排除的系统托管目录（不展示在界面中，防止误开）。 */
export const SYSTEM_ALWAYS_EXCLUDES: string[] = ['Trash', 'Recent', 'appdata'];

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
];
