/** 目录树节点。children 为空且 loaded=false 表示"还没展开过"。 */
export class TreeNode {
  readonly path: string;
  readonly name: string;
  readonly depth: number;
  /** 命中当前生效的排除名单时才为 true；名单开关变化会就地重算，故不设为 readonly。 */
  blocked: boolean;
  expanded: boolean = false;
  loaded: boolean = false;
  loading: boolean = false;
  children: TreeNode[] = [];

  constructor(path: string, name: string, depth: number, blocked: boolean) {
    this.path = path;
    this.name = name;
    this.depth = depth;
    this.blocked = blocked;
  }
}
