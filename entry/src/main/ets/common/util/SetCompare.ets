/**
 * 字符串集合工具。
 *
 * 勾选结果、排除名单这类数组的语义都是「集合」：顺序不参与结果。
 * 用户点开一个勾选又点回去、关掉一个开关又打开，数组顺序可能变了、
 * 甚至经历了一串中间状态，但集合内容与初始一致——这时不该算「有修改」。
 */

/** 去重并按码元排序，得到可逐项比较的规范形式。 */
export function canonicalSet(items: string[]): string[] {
  const result: string[] = [];
  for (const item of items) {
    if (result.indexOf(item) < 0) {
      result.push(item);
    }
  }
  result.sort((a: string, b: string): number => (a < b ? -1 : (a > b ? 1 : 0)));
  return result;
}

/** 两个数组按集合语义是否相等（忽略顺序与重复）。 */
export function sameSet(a: string[], b: string[]): boolean {
  const left: string[] = canonicalSet(a);
  const right: string[] = canonicalSet(b);
  if (left.length !== right.length) {
    return false;
  }
  for (let i = 0; i < left.length; i++) {
    if (left[i] !== right[i]) {
      return false;
    }
  }
  return true;
}
