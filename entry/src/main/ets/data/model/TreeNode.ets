/** 目录树节点。children 为空且 loaded=false 表示"还没展开过"。 */
@ObservedV2
export class TreeNode {
  readonly path: string;
  readonly name: string;
  readonly depth: number;
  /** 命中当前生效的排除名单时才为 true；名单开关变化会就地重算，故用 @Trace 驱动单行刷新。 */
  @Trace blocked: boolean;
  @Trace expanded: boolean = false;
  @Trace loaded: boolean = false;
  children: TreeNode[] = [];

  constructor(path: string, name: string, depth: number, blocked: boolean) {
    this.path = path;
    this.name = name;
    this.depth = depth;
    this.blocked = blocked;
  }
}
