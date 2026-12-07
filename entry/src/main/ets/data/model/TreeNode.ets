import { STATE_EMPTY } from '../../domain/TreeState';

/** 目录树节点。children 为空且 loaded=false 表示"还没展开过"。 */
@ObservedV2
export class TreeNode {
  readonly path: string;
  readonly name: string;
  readonly depth: number;
  readonly parent: TreeNode | null;
  /** 命中当前生效的排除名单或其祖先被排除时为 true；名单开关变化会就地重算，故用 @Trace 驱动单行刷新。 */
  @Trace blocked: boolean;
  /** 三态勾选状态（checked / partial / empty），由 ViewModel 同步更新，@Trace 精准驱动单行复选框刷新。 */
  @Trace checkState: string = STATE_EMPTY;
  @Trace expanded: boolean = false;
  @Trace loaded: boolean = false;
  @Trace hasChildren: boolean = false;
  children: TreeNode[] = [];

  constructor(path: string, name: string, depth: number, blocked: boolean, parent: TreeNode | null = null) {
    this.path = path;
    this.name = name;
    this.depth = depth;
    this.blocked = blocked;
    this.parent = parent;
  }
}
