import {
  DEFAULT_EXCLUDES, DefaultExclude, SYSTEM_ALWAYS_EXCLUDES,
} from '../common/constants/DefaultExcludes';

/** 名字级排除与勾选冲突时，界面需要知道该关哪一边。 */
export const BLOCK_SOURCE_SYSTEM: string = 'system';
export const BLOCK_SOURCE_DEFAULT: string = 'default';
export const BLOCK_SOURCE_CUSTOM: string = 'custom';

/** 与 Rust `sanitize_exclude_names` 对齐的硬上限：名单总数 1024 项，单项 512 UTF-8 字节。 */
export const MAX_EXCLUDE_NAMES: number = 1024;
export const MAX_EXCLUDE_NAME_BYTES: number = 512;

/** 添加/校验自定义排除项的结果：失败时带上可直接展示的原因。 */
export interface AddExcludeCheck {
  ok: boolean;
  reason: string;
}

/**
 * 仅折叠 ASCII `A-Z` 的大小写，其余字符（如 `Ä`/`ä`）原样保留。
 *
 * 必须与 Rust 的 `eq_ignore_ascii_case` 行为一致：JS 原生的 `toLowerCase()` 是 Unicode
 * 折叠，会把 `Ärger` 与 `ärger` 判成同名，导致界面把它置灰/剪枝、Rust 却照常扫描，
 * 或反过来——「界面说已排除、引擎仍在扫」正是 P2-32 的分叉来源。
 */
export function asciiLowerCase(value: string): string {
  let needsFold: boolean = false;
  for (let i: number = 0; i < value.length; i++) {
    const code: number = value.charCodeAt(i);
    if (code >= 65 && code <= 90) {
      needsFold = true;
      break;
    }
  }
  if (!needsFold) {
    return value;
  }
  let out: string = '';
  for (let i: number = 0; i < value.length; i++) {
    const code: number = value.charCodeAt(i);
    out += (code >= 65 && code <= 90) ? String.fromCharCode(code + 32) : value.charAt(i);
  }
  return out;
}

/** 纯 TS 的 UTF-8 字节长度（不依赖 TextEncoder，domain-guard 的 node 与 ArkTS 行为一致）。 */
export function utf8ByteLength(text: string): number {
  let bytes: number = 0;
  for (let i: number = 0; i < text.length; i++) {
    const code: number = text.charCodeAt(i);
    if (code <= 0x7f) {
      bytes += 1;
    } else if (code <= 0x7ff) {
      bytes += 2;
    } else if (code >= 0xd800 && code <= 0xdbff && i + 1 < text.length) {
      const next: number = text.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        bytes += 4;
        i++;
      } else {
        bytes += 3;
      }
    } else {
      bytes += 3;
    }
  }
  return bytes;
}

/**
 * 排除策略：把「默认名单的启用状态」和「用户自定义名单」合成为一份生效名单。
 *
 * 这是唯一决定"哪些目录名不扫"的地方：目录树的置灰状态与扫描参数都从这里取，
 * 避免界面显示与引擎行为分叉。大小写比较一律走 {@link asciiLowerCase}，与 Rust 对齐。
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

  /** 用户自定义名单里是否已含该名字（仅 ASCII 忽略大小写，与 Rust 扫描剪枝一致）。 */
  static containsName(list: string[], name: string): boolean {
    for (const item of list) {
      if (ExcludePolicy.sameName(item, name)) {
        return true;
      }
    }
    return false;
  }

  /**
   * 授权根路径上的严格上级目录段。
   *
   * 例如根 `/storage/Users/currentUser` → `['storage', 'Users']`。这些名字一旦进入排除名单，
   * 「按完整路径所有段匹配」的规则会把整棵索引清空；它们不是根内的可选目录，必须拦截。
   * 根自身末级段（`currentUser`）不算上级：排除名为 `currentUser` 的子目录仍有意义。
   */
  static ancestorSegmentsOf(rootPath: string): string[] {
    const normalized: string = rootPath.replace(/\\/g, '/').replace(/\/+$/, '');
    const parts: string[] = normalized.split('/').filter((seg: string): boolean => seg.length > 0);
    if (parts.length <= 1) {
      return [];
    }
    parts.pop();
    return parts;
  }

  /** 新增的名字是否命中授权根上级段（仅 ASCII 忽略大小写）。 */
  static isRootAncestorName(name: string, ancestorSegments: string[]): boolean {
    return ExcludePolicy.containsName(ancestorSegments, name);
  }

  /**
   * 校验新增自定义排除项。
   *
   * `includedLeafNames` 是当前已勾选目录的末级名：若用户刚勾了「文档」又想把
   * 「文档」加进排除名单，两个动作互相矛盾。此时不猜意图，直接拒绝并告知去改哪边——
   * 静默让其中一个生效都会让用户困惑"我刚才的操作去哪了"。
   *
   * `rootAncestorSegments` 传入授权根的上级段（{@link ExcludePolicy.ancestorSegmentsOf}），
   * 拦住 `Users` 这类会让冷启动快照恢复时整棵索引被误排除的名字；`disabledDefaults` 用于
   * 准确计算生效名单总量是否越过 1024 上限（两个参数都有默认值，兼容既有三参调用）。
   */
  static checkAddCustom(
    customNames: string[],
    includedLeafNames: string[],
    raw: string,
    rootAncestorSegments: string[] = [],
    disabledDefaults: string[] = []): AddExcludeCheck {
    const name: string = raw.trim();
    if (name.length === 0) {
      return { ok: false, reason: '请输入要排除的目录名。' };
    }
    const byteLength: number = utf8ByteLength(name);
    if (byteLength > MAX_EXCLUDE_NAME_BYTES) {
      return {
        ok: false,
        reason: `目录名过长：最长 ${MAX_EXCLUDE_NAME_BYTES} 字节（当前 ${byteLength} 字节），请缩短后重试。`,
      };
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
    if (ExcludePolicy.isRootAncestorName(name, rootAncestorSegments)) {
      return {
        ok: false,
        reason: `「${name}」是授权根路径上的上级目录名，排除它会误伤整个已授权范围，请换一个根内目录名。`,
      };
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
    const effectiveTotal: number = ExcludePolicy.effectiveNames(disabledDefaults, customNames).length;
    if (effectiveTotal + 1 > MAX_EXCLUDE_NAMES) {
      return {
        ok: false,
        reason: `生效排除名单已达 ${MAX_EXCLUDE_NAMES} 项上限，无法继续添加。`,
      };
    }
    return { ok: true, reason: '' };
  }

  /**
   * 保存前/加载后的整表校验：与后端 `sanitize_exclude_names` 的上限保持一致，
   * 任何一项不合法都在界面给出明确原因，而不是让 NAPI 静默截断或抛错。
   */
  static validateCustomNames(
    customNames: string[],
    disabledDefaults: string[],
    rootPath: string): AddExcludeCheck {
    const ancestors: string[] = ExcludePolicy.ancestorSegmentsOf(rootPath);
    const seen: string[] = [];
    for (const raw of customNames) {
      const name: string = raw.trim();
      if (name.length === 0) {
        return { ok: false, reason: '自定义排除名单中存在空名称，请删除后重试。' };
      }
      const byteLength: number = utf8ByteLength(name);
      if (byteLength > MAX_EXCLUDE_NAME_BYTES) {
        return {
          ok: false,
          reason: `排除目录名「${name.substring(0, 16)}…」过长：最长 ${MAX_EXCLUDE_NAME_BYTES} 字节（当前 ${byteLength} 字节）。`,
        };
      }
      if (ExcludePolicy.isRootAncestorName(name, ancestors)) {
        return {
          ok: false,
          reason: `「${name}」是授权根路径上的上级目录名，会误伤整个已授权范围，请删除后再保存。`,
        };
      }
      if (ExcludePolicy.containsName(seen, name)) {
        return { ok: false, reason: `自定义排除名单中存在重复项「${name}」，请删除多余项后再保存。` };
      }
      seen.push(name);
    }
    const effectiveTotal: number = ExcludePolicy.effectiveNames(disabledDefaults, customNames).length;
    if (effectiveTotal > MAX_EXCLUDE_NAMES) {
      return {
        ok: false,
        reason: `生效排除名单共 ${effectiveTotal} 项，超过 ${MAX_EXCLUDE_NAMES} 项上限，请删除部分自定义项后再保存。`,
      };
    }
    return { ok: true, reason: '' };
  }

  /**
   * 清理历史偏好里已不合法的自定义排除项（空名、超 512 字节、命中授权根上级段、重复、超总量），
   * 避免旧数据在本次升级后继续造成「界面显示生效、引擎静默丢弃」或冷启动整棵索引为空。
   * 保持原始顺序，返回新数组。
   */
  static sanitizeCustomNames(
    customNames: string[],
    rootPath: string,
    disabledDefaults: string[]): string[] {
    const ancestors: string[] = ExcludePolicy.ancestorSegmentsOf(rootPath);
    const kept: string[] = [];
    for (const raw of customNames) {
      const name: string = raw.trim();
      if (name.length === 0 || utf8ByteLength(name) > MAX_EXCLUDE_NAME_BYTES) {
        continue;
      }
      if (ExcludePolicy.isRootAncestorName(name, ancestors)) {
        continue;
      }
      if (ExcludePolicy.containsName(kept, name)) {
        continue;
      }
      const candidate: string[] = kept.concat([name]);
      if (ExcludePolicy.effectiveNames(disabledDefaults, candidate).length > MAX_EXCLUDE_NAMES) {
        continue;
      }
      kept.push(name);
    }
    return kept;
  }

  private static sameName(a: string, b: string): boolean {
    return asciiLowerCase(a) === asciiLowerCase(b);
  }

  private static pushUnique(list: string[], name: string): void {
    if (!ExcludePolicy.containsName(list, name)) {
      list.push(name);
    }
  }
}
