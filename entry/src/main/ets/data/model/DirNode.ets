/** 目录树一层的子目录条目；blocked 表示命中黑名单，界面置灰不可勾选。 */
export interface DirNode {
  name: string;
  blocked: boolean;
}
