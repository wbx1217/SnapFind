import { MERGE_DROP, MERGE_NEW, planMerge } from '../.build/domain/ResultMerge.ts';
import { describe, it, expect } from '../harness.ts';

/** 按计划把「旧路径序列」应用成「新的结果序列」，用于断言计划本身的正确性。 */
function applyPlan(prev: string[], next: string[], plan: number[]): string[] {
  const out: string[] = [];
  for (let i = 0; i < next.length; i++) {
    const at: number = plan[i];
    if (at === MERGE_DROP) {
      continue;
    }
    if (at === MERGE_NEW) {
      out.push(next[i]);
    } else {
      // 复用的前提是「旧对象就是这一条」，路径对不上说明计划错位。
      if (prev[at] !== next[i]) {
        throw new Error(`复用错位：next[${i}]=${next[i]} 复用了 prev[${at}]=${prev[at]}`);
      }
      out.push(prev[at]);
    }
  }
  return out;
}

describe('ResultMerge', () => {
  it('空旧数组时全部新建', () => {
    const plan = planMerge([], ['a', 'b']);
    expect(plan).assertArray([MERGE_NEW, MERGE_NEW]);
  });

  it('新结果为空时计划为空', () => {
    expect(planMerge(['a', 'b'], []).length).assertEqual(0);
  });

  it('完全相同的序列逐个复用原位对象', () => {
    const plan = planMerge(['a', 'b', 'c'], ['a', 'b', 'c']);
    expect(plan).assertArray([0, 1, 2]);
  });

  it('顺序变化时按旧数组下标复用，不按位置', () => {
    const plan = planMerge(['a', 'b', 'c'], ['c', 'a']);
    expect(plan).assertArray([2, 0]);
  });

  it('尾部追加：保留的复用，新增的新建', () => {
    const plan = planMerge(['a', 'b'], ['a', 'b', 'c']);
    expect(plan).assertArray([0, 1, MERGE_NEW]);
  });

  it('中间删除：后面的项仍复用原对象', () => {
    const plan = planMerge(['a', 'b', 'c'], ['a', 'c']);
    expect(plan).assertArray([0, 2]);
  });

  it('新结果内部重复 path 只保留第一条', () => {
    const plan = planMerge([], ['a', 'a', 'b']);
    expect(plan).assertArray([MERGE_NEW, MERGE_DROP, MERGE_NEW]);
    expect(applyPlan([], ['a', 'a', 'b'], plan)).assertArray(['a', 'b']);
  });

  it('旧数组有重复 path 时固定复用第一条', () => {
    const plan = planMerge(['a', 'a', 'b'], ['a', 'b']);
    expect(plan).assertArray([0, 2]);
  });

  it('整批替换：旧的全消失、新的全新建', () => {
    const plan = planMerge(['a', 'b'], ['x', 'y']);
    expect(plan).assertArray([MERGE_NEW, MERGE_NEW]);
  });

  it('200 组伪随机重排：应用后等于去重的新序列，且复用项路径一致', () => {
    let seed = 20261205;
    const rand = (n: number): number => {
      seed = (seed * 1103515245 + 12345) % 2147483648;
      return seed % n;
    };
    const pool: string[] = [];
    for (let i = 0; i < 12; i++) {
      pool.push(`p${i}`);
    }

    for (let round = 0; round < 200; round++) {
      const prev: string[] = [];
      const next: string[] = [];
      const prevLen: number = rand(8);
      const nextLen: number = rand(10);
      for (let i = 0; i < prevLen; i++) {
        prev.push(pool[rand(pool.length)]);
      }
      for (let i = 0; i < nextLen; i++) {
        next.push(pool[rand(pool.length)]);
      }

      const plan = planMerge(prev, next);
      expect(plan.length).assertEqual(next.length);

      // 去重后的期望序列：保留首次出现。
      const expected: string[] = [];
      const seen = new Set<string>();
      for (const path of next) {
        if (!seen.has(path)) {
          seen.add(path);
          expected.push(path);
        }
      }
      expect(applyPlan(prev, next, plan)).assertArray(expected);
    }
  });
});
