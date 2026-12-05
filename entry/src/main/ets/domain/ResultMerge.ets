/**
 * 结果复用的计划：对每个「新结果位置」指出可以复用旧数组里的哪一个对象。
 *
 * 为什么需要它：
 * Repeat 懒加载模式判断刷新是「比较当前索引处的 item 是否变化」。如果每次搜索都
 * 构造新对象，即使内容完全没变，可见行也会被判定为变化、白走一遍属性更新。
 * 更关键的是高亮区间（ranges）是 @Trace 字段——只有复用同一个对象、只改字段，
 * 才能验证「Repeat 的节点更新」与「V2 的属性订阅」能叠加，而不是互相覆盖。
 *
 * 为什么返回计划而不是直接构造数组：
 * 这一层是纯字符串运算，node 可直接跑（tools/domain-guard）；ResultItem 带
 * @ObservedV2 与 .so 类型，属于 data 层，由调用方按计划执行。
 */

/** 计划值：新建一个结果对象。 */
export const MERGE_NEW: number = -1;
/** 计划值：丢弃。新结果内部出现重复 path 时，只保留第一次出现的那条。 */
export const MERGE_DROP: number = -2;

/**
 * 逐位生成复用计划，返回值长度与 nextPaths 相同。
 *
 * 值 >= 0：复用 prevPaths 中该下标的对象；
 * MERGE_NEW：新建；
 * MERGE_DROP：丢弃（同一批结果里 path 重复）。
 */
export function planMerge(prevPaths: string[], nextPaths: string[]): number[] {
  const prevAt: Map<string, number> = new Map<string, number>();
  for (let i = 0; i < prevPaths.length; i++) {
    // 旧数组理论上已去重；万一有重复，固定复用第一条，保证同一 path 的对象身份不变。
    if (!prevAt.has(prevPaths[i])) {
      prevAt.set(prevPaths[i], i);
    }
  }

  const seen: Set<string> = new Set<string>();
  const plan: number[] = [];
  for (let i = 0; i < nextPaths.length; i++) {
    const path: string = nextPaths[i];
    if (seen.has(path)) {
      plan.push(MERGE_DROP);
      continue;
    }
    seen.add(path);
    const at: number | undefined = prevAt.get(path);
    plan.push(at === undefined ? MERGE_NEW : at);
  }
  return plan;
}
