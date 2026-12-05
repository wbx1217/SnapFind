/**
 * 列表差异计划：把「旧路径序列 → 新路径序列」翻译成一串可顺序执行的操作。
 *
 * 为什么单独放在 domain：这是一段纯函数，输入输出都是数组，没有任何平台依赖，
 * 可以脱离模拟器直接测（tools/domain-guard）。数据源只负责「照着计划 splice + 通知」。
 *
 * 为什么不产生「移动」操作：
 * 唯一会真正改变相对顺序的场景是空查询下的 mtime 重排。IDataSource 的 onDataMove
 * 需要正确的 from/to 映射，算错一次就是整表错位；用「先删后插」表达同样的结果，
 * 代价只是被移动的行重建一次，而这个场景（扫描中空查询）本来就在频繁变化。
 */

/** 用字面量联合而不是 enum：node 的类型擦除不支持 enum，domain 层要能直接被 node 执行。 */
export type ListOpKind = 'insert' | 'delete';

export interface ListOp {
  kind: ListOpKind;
  /** 操作发生时的下标（针对「已应用前面所有操作」的数组）。 */
  index: number;
}

/** 在 work 数组中从 from 开始找 target，找不到返回 -1。 */
function indexFrom(work: string[], target: string, from: number): number {
  for (let i = from; i < work.length; i++) {
    if (work[i] === target) {
      return i;
    }
  }
  return -1;
}

/**
 * 贪心对齐：从 0 开始逐位比较，位置相同就跳过；不同则看目标项是否在后方存在——
 * 存在就把中间的旧项删掉（它们要么已消失，要么稍后作为插入补回），不存在就直接插入。
 *
 * 返回的操作必须按顺序应用，因为每个 index 都是基于前序操作应用后的数组计算的。
 */
export function planListDiff(prev: string[], next: string[]): ListOp[] {
  const ops: ListOp[] = [];
  const work: string[] = prev.slice();
  let i = 0;

  while (i < next.length) {
    if (i < work.length && work[i] === next[i]) {
      i++;
      continue;
    }
    const found: number = indexFrom(work, next[i], i);
    if (found >= 0) {
      // 从后往前删，下标才不会在删除过程中失效。
      for (let k = found - 1; k >= i; k--) {
        work.splice(k, 1);
        ops.push({ kind: 'delete', index: k });
      }
      i++;
    } else {
      work.splice(i, 0, next[i]);
      ops.push({ kind: 'insert', index: i });
      i++;
    }
  }

  // 目标已经走完，剩下的旧项全部删除（从末尾开始，下标天然有效）。
  while (work.length > next.length) {
    work.pop();
    ops.push({ kind: 'delete', index: work.length });
  }

  return ops;
}

/**
 * 按路径去重，保留第一次出现的那条。
 *
 * 身份的唯一性是 LazyForEach 键值的命门，不能只靠上游「根集合已归一化所以不会重复」：
 * 上游一旦漏一个，表现就是键值冲突、行错乱。这里兜住，最差只是少一条。
 */
export function dedupeByPath<T>(items: T[], pathOf: (item: T) => string): T[] {
  const seen = new Set<string>();
  const unique: T[] = [];
  for (let i = 0; i < items.length; i++) {
    const key: string = pathOf(items[i]);
    if (!seen.has(key)) {
      seen.add(key);
      unique.push(items[i]);
    }
  }
  return unique;
}
