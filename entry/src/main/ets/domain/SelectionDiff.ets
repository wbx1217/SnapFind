import { sameSet } from '../common/util/SetCompare';

/**
 * 勾选结果的可比较视图。
 *
 * 只描述「选了什么」，不含 saved 这类持久化状态——判断「有没有改动」时
 * 与之无关，混在一起会让比较逻辑被动追随存储格式的变化。
 */
export interface SelectionValues {
  includes: string[];
  excludes: string[];
  customExcludeNames: string[];
  disabledDefaults: string[];
}

/**
 * 两份勾选结果在内容上是否一致。
 *
 * 为什么不能用「用户是否操作过」来替代：勾了又取消、关掉开关又打开、
 * 加了自定义项又删掉，最终内容与初始完全相同，此时任何按钮都不该提示有修改。
 * 数组顺序与重复都不参与判断，因为这三者的语义都是集合。
 */
export function sameSelection(a: SelectionValues, b: SelectionValues): boolean {
  return sameSet(a.includes, b.includes)
    && sameSet(a.excludes, b.excludes)
    && sameSet(a.customExcludeNames, b.customExcludeNames)
    && sameSet(a.disabledDefaults, b.disabledDefaults);
}
