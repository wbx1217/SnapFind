export const KIND_ALL: number = 0xFFFFFFFF;
export const KIND_DOCUMENT: number = 1 << 0;
export const KIND_IMAGE: number = 1 << 1;
export const KIND_VIDEO: number = 1 << 2;
export const KIND_AUDIO: number = 1 << 3;
export const KIND_ARCHIVE: number = 1 << 4;
export const KIND_CODE: number = 1 << 5;
export const KIND_FOLDER: number = 1 << 6;
export const KIND_OTHER: number = 1 << 7;

/**
 * 排序字段。数值编码与 Rust 侧 `SortField` 一一对应，改动必须两边同步。
 *
 * 名称排在 0：它不依赖 stat，扫描期间也永远精确，是最安全的默认值。
 */
export const SORT_NAME: number = 0;
export const SORT_MTIME: number = 1;
export const SORT_SIZE: number = 2;

/** 一次排序选择：字段 + 方向。 */
export class SortOrder {
  readonly field: number;
  readonly asc: boolean;

  constructor(field: number, asc: boolean) {
    this.field = field;
    this.asc = asc;
  }

  /**
   * 默认排序：按修改时间降序（最近改过的在前）。
   *
   * 为什么不是名称升序：用户打开搜索框的第一批结果应该是「我最近动过的文件」，
   * 这比字典序更符合直觉。名称升序仍可选，只是不作为默认。
   */
  static defaultOrder(): SortOrder {
    return new SortOrder(SORT_MTIME, false);
  }

  static of(field: number, asc: boolean): SortOrder {
    return new SortOrder(field, asc);
  }

  equals(other: SortOrder): boolean {
    return this.field === other.field && this.asc === other.asc;
  }

  /** 与已存配置比较用：编码成字符串，Preferences 里只存这个。 */
  encode(): string {
    return `${this.field}:${this.asc ? 1 : 0}`;
  }

  static decode(raw: string, fallback: SortOrder): SortOrder {
    const parts: string[] = raw.split(':');
    // 空串必须排除：`Number('') === 0` 恰好等于 SORT_NAME，
    // 不加这层会让 ":" 解成「名称降序」而不是 fallback。
    if (parts.length !== 2 || parts[0].length === 0 || parts[1].length === 0) {
      return fallback;
    }
    const field: number = Number(parts[0]);
    if (field !== SORT_NAME && field !== SORT_MTIME && field !== SORT_SIZE) {
      return fallback;
    }
    // 方向只认 '0'/'1'，别把 'true' / ' 1' 之类悄悄当成合法值。
    if (parts[1] !== '0' && parts[1] !== '1') {
      return fallback;
    }
    return new SortOrder(field, parts[1] === '1');
  }

  /** 菜单文案。 */
  label(): string {
    switch (this.field) {
      case SORT_MTIME:
        return this.asc ? '修改时间（最早）' : '修改时间（最近）';
      case SORT_SIZE:
        return this.asc ? '大小（最小）' : '大小（最大）';
      default:
        return this.asc ? '名称（A→Z）' : '名称（Z→A）';
    }
  }

  /**
   * 该排序是否依赖 stat 结果。
   *
   * 名称不依赖：扫描期间也能给出精确顺序，所以切到它无需任何提示。
   * 时间与大小依赖：扫描未完成时顺序依据可能是旧值，界面需要说明。
   */
  dependsOnMeta(): boolean {
    return this.field !== SORT_NAME;
  }
}
