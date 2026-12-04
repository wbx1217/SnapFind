import { canonicalSet, sameSet } from '../common/util/SetCompare';

/**
 * 引擎扫描参数快照：扫描根 + 生效的名字级排除 + 路径级排除。
 *
 * 这三个数组的语义都是「集合」，顺序不参与扫描结果，所以按集合语义比较，
 * 否则用户只是进目录页看一眼又返回、includes 的加载顺序变了一点，
 * 就会被误判成「配置变了」而白扫一遍。
 */
export class ScanConfig {
  readonly roots: string[];
  readonly excludeNames: string[];
  readonly excludePaths: string[];

  private constructor(roots: string[], excludeNames: string[], excludePaths: string[]) {
    this.roots = roots;
    this.excludeNames = excludeNames;
    this.excludePaths = excludePaths;
  }

  static of(roots: string[], excludeNames: string[], excludePaths: string[]): ScanConfig {
    return new ScanConfig(canonicalSet(roots), canonicalSet(excludeNames), canonicalSet(excludePaths));
  }

  isEmpty(): boolean {
    return this.roots.length === 0;
  }

  equals(other: ScanConfig): boolean {
    return sameSet(this.roots, other.roots)
      && sameSet(this.excludeNames, other.excludeNames)
      && sameSet(this.excludePaths, other.excludePaths);
  }

  /** 日志用：一眼看出本次扫描范围的规模。 */
  describe(): string {
    return `roots=${this.roots.length} names=${this.excludeNames.length} paths=${this.excludePaths.length}`;
  }
}
