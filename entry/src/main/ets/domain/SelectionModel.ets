/**
 * 目录勾选状态：包含集合 + 排除集合，最深匹配优先。
 * 不记录用户点过的每个节点，只保留能表达结果的最小集合。
 */
import { asciiLowerCase } from './ExcludePolicy';

export class SelectionModel {
  private includes: string[] = [];
  private excludes: string[] = [];

  load(includes: string[], excludes: string[]): void {
    this.includes = includes.slice();
    this.excludes = excludes.slice();
    this.normalize();
  }

  getIncludes(): string[] {
    return this.includes.slice();
  }

  getExcludes(): string[] {
    return this.excludes.slice();
  }

  isEmpty(): boolean {
    return this.includes.length === 0;
  }

  /** child 等于 parent 或位于其下。 */
  static isUnder(child: string, parent: string): boolean {
    if (child === parent) {
      return true;
    }
    const prefix: string = parent.endsWith('/') ? parent : `${parent}/`;
    return child.startsWith(prefix);
  }

  /** child 严格位于 parent 之下（不含相等）。 */
  static isStrictlyUnder(child: string, parent: string): boolean {
    return child !== parent && SelectionModel.isUnder(child, parent);
  }

  /** 最深匹配决定状态：更深的排除可以覆盖上层包含（用于“排除某子目录”）。 */
  private nearestKind(path: string): string {
    let kind: string = 'none';
    let bestLength: number = -1;
    for (const item of this.includes) {
      if (SelectionModel.isUnder(path, item) && item.length > bestLength) {
        bestLength = item.length;
        kind = 'include';
      }
    }
    for (const item of this.excludes) {
      if (SelectionModel.isUnder(path, item) && item.length > bestLength) {
        bestLength = item.length;
        kind = 'exclude';
      }
    }
    return kind;
  }

  isChecked(path: string): boolean {
    return this.nearestKind(path) === 'include';
  }

  /** 自身未勾选，但子孙里有勾选项 → 半选。 */
  isIndeterminate(path: string): boolean {
    if (this.isChecked(path)) {
      return false;
    }
    for (const item of this.includes) {
      if (SelectionModel.isStrictlyUnder(item, path)) {
        return true;
      }
    }
    return false;
  }

  /**
   * 自身在范围内，但子孙里有被排除的项。
   *
   * 「勾了父级再取消某个子级」是合法的收窄，此时父级不应再显示全选，
   * 否则用户看不到自己刚才那一下起作用了。
   */
  hasExcludedDescendant(path: string): boolean {
    for (const item of this.excludes) {
      if (SelectionModel.isStrictlyUnder(item, path)) {
        return true;
      }
    }
    return false;
  }

  toggle(path: string, checked: boolean): void {
    this.includes = this.includes.filter((item: string) => item !== path);
    this.excludes = this.excludes.filter((item: string) => item !== path);
    if (checked) {
      // 勾选一个节点等于「整个子树都要」：清掉该子树下的历史挖洞，
      // 否则会出现「父级打勾、子级仍被排除」的自相矛盾状态。
      this.excludes = this.excludes.filter(
        (item: string) => !SelectionModel.isStrictlyUnder(item, path));
      this.includes.push(path);
    } else {
      // 取消一个节点 = 取消其整个子树：连同「挖洞后再勾回来」的更深 include 一并移除。
      // 只删自身会留下 includes=['/u/docs/a'] + excludes=['/u'] 这种「取消父级却还在扫子孙」
      // 的残留（normalize 会把它当成显式回选保留下来）。
      this.includes = this.includes.filter(
        (item: string) => !SelectionModel.isStrictlyUnder(item, path));
      if (this.coveredByIncludeAncestor(path)) {
        // 只有本来在包含范围内，取消才有意义，才需要记一条排除项。
        this.excludes.push(path);
      }
    }
    this.normalize();
  }

  private coveredByIncludeAncestor(path: string): boolean {
    for (const item of this.includes) {
      if (SelectionModel.isStrictlyUnder(path, item)) {
        return true;
      }
    }
    return false;
  }

  /**
   * 归一化为最小、无矛盾的三态表达：
   * - 同一路径既包含又排除时显式包含胜出（旧数据/根展开可能带进这种记录）；
   * - include 去掉被祖先 include 覆盖的冗余项；但「排除祖先之下再显式回选更深目录」必须保留
   *   （P1-06/P2-31 的挖洞回选语义：`includes=[/u,/u/docs/a] + excludes=[/u/docs]`）；
   * - exclude 去掉被祖先 exclude 覆盖的项，以及和任何 include 都无关系的项。
   */
  normalize(): void {
    const rawIncludes: string[] = Array.from(new Set<string>(this.includes));
    const rawExcludes: string[] = Array.from(new Set<string>(this.excludes));

    // 同一路径不能既在包含集合又在排除集合：显式勾选优先，排除项先剔除。
    const effectiveExcludes: string[] = rawExcludes.filter(
      (item: string) => rawIncludes.indexOf(item) < 0);

    // include：没有祖先 include → 根；被祖先覆盖时，仅当最近祖先与自身之间存在「生效排除项」
    // 才是有意义的回选。判断「最近祖先」而非「任意祖先」，避免把「已回选目录内部更高一层的
    // 子孙 include」误当成新的回选（那是冗余项，应被吸收）。
    const keptIncludes: string[] = rawIncludes.filter((item: string, index: number) => {
      let nearestAncestor: string = '';
      for (let i: number = 0; i < rawIncludes.length; i++) {
        if (i === index) {
          continue;
        }
        const other: string = rawIncludes[i];
        if (SelectionModel.isStrictlyUnder(item, other) && other.length > nearestAncestor.length) {
          nearestAncestor = other;
        }
      }
      if (nearestAncestor.length === 0) {
        return true;
      }
      return effectiveExcludes.some((blocked: string) =>
        SelectionModel.isStrictlyUnder(blocked, nearestAncestor) && SelectionModel.isUnder(item, blocked));
    });

    // 被祖先 exclude 覆盖的更细排除项是冗余的（最深匹配结果相同），只保留最浅的那条，
    // 避免「排除 docs」后继续保留 docs/a、docs/b 让排除列表越滚越长。
    const dedupedExcludes: string[] = effectiveExcludes.filter((item: string, index: number) =>
      !effectiveExcludes.some((other: string, otherIndex: number) =>
        otherIndex !== index && SelectionModel.isStrictlyUnder(item, other)));

    const keptExcludes: string[] = dedupedExcludes
      .filter((item: string) => {
        for (const includePath of keptIncludes) {
          // 排除项要么落在某个包含根内，要么内部又包含了更深的根（挖洞），否则无意义。
          if (SelectionModel.isUnder(item, includePath) ||
            SelectionModel.isStrictlyUnder(includePath, item)) {
            return true;
          }
        }
        return false;
      });

    this.includes = keptIncludes;
    this.excludes = keptExcludes;
  }

  /** 提取 path 在 rootPath 之下的相对路径各段名称。 */
  static relativeSegments(path: string, rootPath: string): string[] {
    let rel: string = path;
    if (rootPath.length > 0) {
      if (path === rootPath) {
        return [];
      }
      const prefix: string = rootPath.endsWith('/') ? rootPath : `${rootPath}/`;
      if (path.startsWith(prefix)) {
        rel = path.substring(prefix.length);
      }
    }
    return rel.split('/').filter((seg: string): boolean => seg.length > 0);
  }

  /** 收集当前所有已选路径（在授权根之下）涉及的全部目录段名，供新增自定义排除规则做冲突校验。 */
  includedSegmentNames(rootPath: string): string[] {
    const seen: Set<string> = new Set<string>();
    const out: string[] = [];
    for (const inc of this.includes) {
      for (const seg of SelectionModel.relativeSegments(inc, rootPath)) {
        const lower: string = asciiLowerCase(seg);
        if (!seen.has(lower)) {
          seen.add(lower);
          out.push(seg);
        }
      }
    }
    return out;
  }

  /**
   * 剔除相对路径段命中生效排除名单（忽略大小写）的已选与挖洞路径，
   * 消除「目录树上已被规则置灰未勾选，但 includes 里仍保留并传给引擎扫描」的自相矛盾。
   */
  pruneByExcludedNames(rootPath: string, excludedNames: string[]): void {
    if (excludedNames.length === 0 || (this.includes.length === 0 && this.excludes.length === 0)) {
      return;
    }
    const blockedLower: Set<string> = new Set<string>();
    for (const name of excludedNames) {
      if (name.length > 0) {
        blockedLower.add(asciiLowerCase(name));
      }
    }
    if (blockedLower.size === 0) {
      return;
    }
    const hitsBlocked = (p: string): boolean => {
      const segs: string[] = SelectionModel.relativeSegments(p, rootPath);
      return segs.some((s: string): boolean => blockedLower.has(asciiLowerCase(s)));
    };
    this.includes = this.includes.filter((p: string): boolean => !hitsBlocked(p));
    this.excludes = this.excludes.filter((p: string): boolean => !hitsBlocked(p));
    this.normalize();
  }
}
