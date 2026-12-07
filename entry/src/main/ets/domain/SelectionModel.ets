/**
 * 目录勾选状态：包含集合 + 排除集合，最深匹配优先。
 * 不记录用户点过的每个节点，只保留能表达结果的最小集合。
 */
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
    } else if (this.coveredByIncludeAncestor(path)) {
      // 只有本来在包含范围内，取消才有意义，才需要记一条排除项。
      this.excludes.push(path);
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

  /** 去掉重复项、被同类祖先覆盖的项；去掉与任何包含项都无关系的排除项。 */
  normalize(): void {
    const rawIncludes: string[] = Array.from(new Set<string>(this.includes));
    const rawExcludes: string[] = Array.from(new Set<string>(this.excludes));

    const keptIncludes: string[] = rawIncludes.filter((item: string, index: number) => {
      const coveredByAncestor: boolean = rawIncludes.some((other: string, otherIndex: number) =>
        otherIndex !== index && SelectionModel.isStrictlyUnder(item, other));
      if (!coveredByAncestor) {
        return true;
      }
      // 被祖先覆盖，但仍需保留的唯一情形：它落在某个排除项之下。
      // 那是「从已排除的目录里要回一个子目录」，删掉会让用户的勾选无声消失。
      return rawExcludes.some((blocked: string) =>
        SelectionModel.isStrictlyUnder(item, blocked));
    });

    const keptExcludes: string[] = rawExcludes
      // 同一路径不能既在包含集合又在排除集合：显式勾选优先。
      // toggle 天然满足这条，但 load 不满足——旧数据、根展开等路径都会带进
      // 这种自相矛盾的记录，表现为「已选范围」和「已排除」同时列出同一行。
      .filter((item: string) => keptIncludes.indexOf(item) < 0)
      .filter((item: string, index: number) =>
        !rawExcludes.some((other: string, otherIndex: number) =>
          otherIndex !== index && SelectionModel.isStrictlyUnder(item, other)))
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
        const lower: string = seg.toLowerCase();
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
        blockedLower.add(name.toLowerCase());
      }
    }
    if (blockedLower.size === 0) {
      return;
    }
    const hitsBlocked = (p: string): boolean => {
      const segs: string[] = SelectionModel.relativeSegments(p, rootPath);
      return segs.some((s: string): boolean => blockedLower.has(s.toLowerCase()));
    };
    this.includes = this.includes.filter((p: string): boolean => !hitsBlocked(p));
    this.excludes = this.excludes.filter((p: string): boolean => !hitsBlocked(p));
    this.normalize();
  }
}
