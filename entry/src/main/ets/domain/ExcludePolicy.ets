import {
  DEFAULT_EXCLUDES, DefaultExclude, SYSTEM_ALWAYS_EXCLUDES,
} from '../common/constants/DefaultExcludes';

/** 名字级排除与勾选冲突时，界面需要知道该关哪一边。 */
export const BLOCK_SOURCE_SYSTEM: string = 'system';
export const BLOCK_SOURCE_DEFAULT: string = 'default';
export const BLOCK_SOURCE_CUSTOM: string = 'custom';

/** 添加自定义排除项的结果：失败时带上可直接展示的原因。 */
export interface AddExcludeCheck {
  ok: boolean;
  reason: string;
}

/**
 * 排除策略：把「默认名单的启用状态」和「用户自定义名单」合成为一份生效名单。
 *
 * 这是唯一决定"哪些目录名不扫"的地方：目录树的置灰状态与扫描参数都从这里取，
 * 避免界面显示与引擎行为分叉。
 */
export class ExcludePolicy {
  /** 是否为系统托管、始终默认排除的目录名（不暴露界面开关）。 */
  static isSystemAlwaysExcluded(name: string): boolean {
    return ExcludePolicy.containsName(SYSTEM_ALWAYS_EXCLUDES, name);
  }

  /** 某个默认项当前是否生效（同时校验 defaultEnabled 与 disabledDefaults，保证界面与引擎一致）。 */
  static isDefaultEnabled(name: string, disabledDefaults: string[]): boolean {
    const item: DefaultExclude | null = ExcludePolicy.findDefault(name);
    if (item === null || !item.defaultEnabled) {
      return false;
    }
    return !ExcludePolicy.containsName(disabledDefaults, item.name);
  }

  /** 按名字找默认项；自定义项返回 null。 */
  static findDefault(name: string): DefaultExclude | null {
    for (const item of DEFAULT_EXCLUDES) {
      if (ExcludePolicy.sameName(item.name, name)) {
        return item;
      }
    }
    return null;
  }

  /** 生效名单 = 系统固定排除 + 启用中的默认项 + 用户自定义项，去重后返回。 */
  static effectiveNames(disabledDefaults: string[], customNames: string[]): string[] {
    const result: string[] = [];
    for (const sysName of SYSTEM_ALWAYS_EXCLUDES) {
      ExcludePolicy.pushUnique(result, sysName);
    }
    for (const item of DEFAULT_EXCLUDES) {
      if (item.defaultEnabled && !ExcludePolicy.containsName(disabledDefaults, item.name)) {
        ExcludePolicy.pushUnique(result, item.name);
      }
    }
    for (const name of customNames) {
      ExcludePolicy.pushUnique(result, name);
    }
    return result;
  }

  /** 界面可见的生效排除项数量（不含底层静默排除的系统目录，与右侧展示严格对齐）。 */
  static visibleEffectiveCount(disabledDefaults: string[], customNames: string[]): number {
    const visible: string[] = [];
    for (const item of DEFAULT_EXCLUDES) {
      if (item.defaultEnabled && !ExcludePolicy.containsName(disabledDefaults, item.name)) {
        ExcludePolicy.pushUnique(visible, item.name);
      }
    }
    for (const name of customNames) {
      if (!ExcludePolicy.isSystemAlwaysExcluded(name)) {
        ExcludePolicy.pushUnique(visible, name);
      }
    }
    return visible.length;
  }

  /** 按分组取默认项，供界面分区渲染。 */
  static itemsInGroup(groupId: string): DefaultExclude[] {
    return DEFAULT_EXCLUDES.filter((item: DefaultExclude) => item.group === groupId);
  }

  /**
   * 某个目录名当前是被哪一类规则挡住的。
   * 返回空串表示未被任何名单命中。
   */
  static blockSource(name: string, disabledDefaults: string[], customNames: string[]): string {
    if (ExcludePolicy.isSystemAlwaysExcluded(name)) {
      return BLOCK_SOURCE_SYSTEM;
    }
    if (ExcludePolicy.isDefaultEnabled(name, disabledDefaults)) {
      return BLOCK_SOURCE_DEFAULT;
    }
    if (ExcludePolicy.containsName(customNames, name)) {
      return BLOCK_SOURCE_CUSTOM;
    }
    return '';
  }

  /** 用户自定义名单里是否已含该名字（忽略大小写）。 */
  static containsName(list: string[], name: string): boolean {
    for (const item of list) {
      if (ExcludePolicy.sameName(item, name)) {
        return true;
      }
    }
    return false;
  }

  /**
   * 校验新增自定义排除项。
   *
   * `includedLeafNames` 是当前已勾选目录的末级名：若用户刚勾了「文档」又想把
   * 「文档」加进排除名单，两个动作互相矛盾。此时不猜意图，直接拒绝并告知去改哪边——
   * 静默让其中一个生效都会让用户困惑"我刚才的操作去哪了"。
   */
  static checkAddCustom(
    customNames: string[], includedLeafNames: string[], raw: string): AddExcludeCheck {
    const name: string = raw.trim();
    if (name.length === 0) {
      return { ok: false, reason: '请输入要排除的目录名。' };
    }
    if (name.indexOf('/') >= 0 || name.indexOf('\\') >= 0) {
      return { ok: false, reason: '仅支持单个目录名，不能包含路径分隔符（/ 或 \\）。' };
    }
    if (name.indexOf('*') >= 0 || name.indexOf('?') >= 0) {
      return { ok: false, reason: '暂不支持通配符（* 或 ?），请输入精确目录名。' };
    }
    if (name.startsWith('.')) {
      return { ok: false, reason: '以「.」开头的隐藏目录已默认跳过，无需添加。' };
    }
    if (ExcludePolicy.containsName(customNames, name)) {
      return { ok: false, reason: `「${name}」已在自定义名单中。` };
    }
    if (ExcludePolicy.isSystemAlwaysExcluded(name)) {
      return {
        ok: false,
        reason: `「${name}」为系统托管目录，已默认自动排除，无需手动添加。`,
      };
    }
    if (ExcludePolicy.findDefault(name) !== null) {
      return {
        ok: false,
        reason: `「${name}」是默认名单项，请用上方的开关控制，避免两处规则互相覆盖。`,
      };
    }
    if (ExcludePolicy.containsName(includedLeafNames, name)) {
      return {
        ok: false,
        reason: `「${name}」已在已选范围中。若要排除它，请先在左侧取消勾选该目录。`,
      };
    }
    return { ok: true, reason: '' };
  }

  private static sameName(a: string, b: string): boolean {
    return a.toLowerCase() === b.toLowerCase();
  }

  private static pushUnique(list: string[], name: string): void {
    if (!ExcludePolicy.containsName(list, name)) {
      list.push(name);
    }
  }
}
