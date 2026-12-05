import { dedupeByPath, planListDiff } from '../.build/domain/ListDiff.ts';
import { sameRanges } from '../.build/common/util/HighlightUtils.ts';
import { describe, it, expect } from '../harness.ts';

// 类型在 node 的类型擦除后不存在，不能按值导入；这里按结构重声明一份。
type ListOp = { kind: 'insert' | 'delete'; index: number };

/**
 * 按计划依次应用操作，返回应用后的数组。
 *
 * 这个函数同时充当「下标合法性」的断言：任何越界的 delete/insert 都会直接抛错，
 * 而不是悄悄 splice 到别的位置。数据源里的真实实现是同一套顺序。
 */
function applyOps(prev: string[], next: string[], ops: ListOp[]): string[] {
  const work: string[] = prev.slice();
  for (const op of ops) {
    if (op.kind === 'delete') {
      if (op.index < 0 || op.index >= work.length) {
        throw new Error(`delete 越界：index=${op.index} len=${work.length}`);
      }
      work.splice(op.index, 1);
    } else {
      if (op.index < 0 || op.index > work.length) {
        throw new Error(`insert 越界：index=${op.index} len=${work.length}`);
      }
      work.splice(op.index, 0, next[op.index]);
    }
  }
  return work;
}

describe('ListDiff', () => {
  it('完全相同的序列不产生任何操作', () => {
    const ops = planListDiff(['a', 'b', 'c'], ['a', 'b', 'c']);
    expect(ops.length).assertEqual(0);
  });

  it('尾部追加只产生插入', () => {
    const next = ['a', 'b', 'c', 'd'];
    const ops = planListDiff(['a', 'b'], next);
    expect(ops.length).assertEqual(2);
    expect(ops.every((op) => op.kind === 'insert')).assertTrue();
    expect(applyOps(['a', 'b'], next, ops)).assertArray(next);
  });

  it('删除中间一条只产生一个删除，且下标是删除前的', () => {
    const prev = ['a', 'b', 'c'];
    const next = ['a', 'c'];
    const ops = planListDiff(prev, next);
    expect(ops.length).assertEqual(1);
    expect(ops[0].kind).assertEqual('delete');
    expect(ops[0].index).assertEqual(1);
    expect(applyOps(prev, next, ops)).assertArray(next);
  });

  it('删除末尾连续多项时下标从后往前递减', () => {
    const prev = ['a', 'b', 'c', 'd'];
    const next = ['a'];
    const ops = planListDiff(prev, next);
    expect(ops.map((op) => op.index)).assertArray([3, 2, 1]);
    expect(applyOps(prev, next, ops)).assertArray(next);
  });

  it('中间插入只产生一个插入', () => {
    const prev = ['a', 'c'];
    const next = ['a', 'b', 'c'];
    const ops = planListDiff(prev, next);
    expect(ops.length).assertEqual(1);
    expect(ops[0].kind).assertEqual('insert');
    expect(ops[0].index).assertEqual(1);
    expect(applyOps(prev, next, ops)).assertArray(next);
  });

  it('顺序颠倒用先删后插表达，不产生 move', () => {
    const prev = ['a', 'b'];
    const next = ['b', 'a'];
    const ops = planListDiff(prev, next);
    expect(ops.some((op) => op.kind === 'delete')).assertTrue();
    expect(ops.some((op) => op.kind === 'insert')).assertTrue();
    expect(applyOps(prev, next, ops)).assertArray(next);
  });

  it('从空列表到有列表', () => {
    const next = ['a', 'b', 'c'];
    const ops = planListDiff([], next);
    expect(ops.length).assertEqual(3);
    expect(applyOps([], next, ops)).assertArray(next);
  });

  it('从有列表到空列表', () => {
    const prev = ['a', 'b', 'c'];
    const ops = planListDiff(prev, []);
    expect(ops.length).assertEqual(3);
    expect(applyOps(prev, [], ops)).assertArray([]);
  });

  it('乱序重排后应用结果等于目标序列（含伪随机用例）', () => {
    // 固定种子的线性同余，保证可复现；目的是把「下标在连续 splice 中失效」这类错误逼出来。
    let seed = 12345;
    const rand = (n: number): number => {
      seed = (seed * 1103515245 + 12345) % 2147483648;
      return seed % n;
    };
    for (let round = 0; round < 200; round++) {
      const prevLen = rand(8);
      const prev: string[] = [];
      for (let i = 0; i < prevLen; i++) {
        prev.push(`p${i}`);
      }
      const pool: string[] = prev.concat(['x0', 'x1', 'x2']);
      const next: string[] = [];
      for (let i = 0; i < pool.length; i++) {
        if (rand(3) > 0) {
          next.push(pool[i]);
        }
      }
      // 随机打乱 next
      for (let i = next.length - 1; i > 0; i--) {
        const j = rand(i + 1);
        const tmp = next[i];
        next[i] = next[j];
        next[j] = tmp;
      }
      const ops = planListDiff(prev, next);
      expect(applyOps(prev, next, ops)).assertArray(next);
    }
  });
});

describe('dedupeByPath', () => {
  it('保留第一次出现的元素', () => {
    const items = [
      { path: '/a', tag: 1 },
      { path: '/b', tag: 2 },
      { path: '/a', tag: 3 },
    ];
    const unique = dedupeByPath(items, (item) => item.path);
    expect(unique.length).assertEqual(2);
    expect(unique[0].tag).assertEqual(1);
    expect(unique[1].tag).assertEqual(2);
  });

  it('无重复时原样返回且保持顺序', () => {
    const items = [{ path: '/b' }, { path: '/a' }];
    const unique = dedupeByPath(items, (item) => item.path);
    expect(unique.map((item) => item.path)).assertArray(['/b', '/a']);
  });
});

describe('sameRanges', () => {
  it('长度不同视为不同', () => {
    expect(sameRanges([{ start: 0, end: 1 }], [])).assertFalse();
  });

  it('内容与顺序都相同才视为相同', () => {
    expect(sameRanges([{ start: 0, end: 2 }, { start: 4, end: 6 }],
      [{ start: 0, end: 2 }, { start: 4, end: 6 }])).assertTrue();
  });

  it('同一区间换了位置视为不同', () => {
    expect(sameRanges([{ start: 0, end: 2 }], [{ start: 3, end: 5 }])).assertFalse();
  });

  it('空区间组视为相同', () => {
    expect(sameRanges([], [])).assertTrue();
  });
});
