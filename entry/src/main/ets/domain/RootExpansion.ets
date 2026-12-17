/**
 * 把「根目录被勾选」展开成它的默认子目录。
 *
 * 根是容器而不是可选项：它天然是扫描起点，勾与不勾没有第二种含义。
 * 旧版本允许勾根（等价于"整个目录都要"），但界面会把它算成一个选择项，
 * 显示成「已选 1 个目录」。加载时统一展开成具体子目录，
 * 新旧数据走同一条路径，不需要在界面上再判断"这个勾要不要显示"。
 *
 * 不校验子目录是否真实存在：目录页与主页各自持有一部分上下文，
 * 若一处过滤、一处不过滤，两边算出的配置会不同，反而触发多余重扫。
 * 不存在的根在扫描时会被直接跳过，代价可以忽略。
 */

/** 根展开迁移结果：includes 与 excludes 必须一起迁移，不能只改包含侧。 */
export interface RootExpansionResult {
  includes: string[];
  excludes: string[];
}

function isUnderOrEqual(child: string, parent: string): boolean {
  if (child === parent) {
    return true;
  }
  const prefix: string = parent.endsWith('/') ? parent : `${parent}/`;
  return child.startsWith(prefix);
}

/**
 * 旧数据迁移：`includes` 含根时展开为默认子目录，同时保留「根勾选 + 某个默认子目录取消勾选」。
 *
 * 旧状态 `includes=[/u] + excludes=[/u/Documents]` 直接展开会得到
 * `includes=[/u/Desktop, /u/Documents, /u/Download] + excludes=[/u/Documents]`；
 * 随后 `SelectionModel.normalize` 按「同一路径包含优先」把 `excludes` 里的
 * `/u/Documents` 抹掉，用户明确排除的 Documents 就静默回到扫描范围（P2-31）。
 *
 * 因此迁移必须成对处理：排除项等于/覆盖某个展开出来的默认子目录时，把该子目录
 * 从展开结果中剔除（而不是留给 normalize 当冲突抹掉）；落在剩余默认子目录更深处
 * 的排除项（挖洞）原样保留，交给 normalize 继续生效。
 *
 * 没有勾根时不做任何展开，includes/excludes 原样返回（拷贝，不共享入参数组）。
 */
export function migrateRootInclude(
  includes: string[],
  excludes: string[],
  rootPath: string,
  defaults: string[]
): RootExpansionResult {
  const originalExcludes: string[] = excludes.slice();
  if (rootPath.length === 0 || includes.indexOf(rootPath) < 0) {
    return { includes: includes.slice(), excludes: originalExcludes };
  }
  const expanded: string[] = [];
  for (const item of includes) {
    if (item !== rootPath && expanded.indexOf(item) < 0) {
      expanded.push(item);
    }
  }
  for (const child of defaults) {
    if (expanded.indexOf(child) < 0) {
      expanded.push(child);
    }
  }
  // 根级排除（/u/Documents 或更上层 /u/... 的排除）命中的默认子目录直接不纳入展开结果。
  const keptIncludes: string[] = expanded.filter((item: string) =>
    !originalExcludes.some((blocked: string) => isUnderOrEqual(item, blocked)));
  return { includes: keptIncludes, excludes: originalExcludes };
}

export function expandRootInclude(
  includes: string[], rootPath: string, defaults: string[]): string[] {
  return migrateRootInclude(includes, [], rootPath, defaults).includes;
}
