/**
 * 极简单测框架。
 *
 * 不用 hypium：它依赖 @ohos 运行时，在 node 里跑不起来。这里的 API 刻意保持
 * 与 hypium 同形（describe / it / expect().assertEqual），
 * 以后要把用例搬进 entry/src/test 时，只需替换 import 与断言方法名。
 */

type Case = { suite: string; name: string; error: Error | null };

const results: Case[] = [];
let currentSuite = '';

export function describe(name: string, body: () => void): void {
  const prev = currentSuite;
  currentSuite = prev.length > 0 ? `${prev} > ${name}` : name;
  body();
  currentSuite = prev;
}

export function it(name: string, body: () => void): void {
  try {
    body();
    results.push({ suite: currentSuite, name, error: null });
  } catch (err) {
    results.push({ suite: currentSuite, name, error: err as Error });
  }
}

function show(value: unknown): string {
  if (Array.isArray(value)) {
    return `[${value.map(show).join(', ')}]`;
  }
  return JSON.stringify(value);
}

export function expect(actual: unknown) {
  return {
    assertEqual(expected: unknown): void {
      if (actual !== expected) {
        throw new Error(`期望 ${show(expected)}，实际 ${show(actual)}`);
      }
    },
    assertTrue(): void {
      if (actual !== true) {
        throw new Error(`期望 true，实际 ${show(actual)}`);
      }
    },
    assertFalse(): void {
      if (actual !== false) {
        throw new Error(`期望 false，实际 ${show(actual)}`);
      }
    },
    /** 数组按顺序逐项比较（不是集合比较）。 */
    assertArray(expected: unknown[]): void {
      if (show(actual) !== show(expected)) {
        throw new Error(`期望 ${show(expected)}，实际 ${show(actual)}`);
      }
    },
    /** 集合比较：忽略顺序与重复。 */
    assertSet(expected: string[]): void {
      const norm = (list: string[]): string[] => Array.from(new Set(list)).sort();
      if (show(norm(actual as string[])) !== show(norm(expected))) {
        throw new Error(`期望集合 ${show(norm(expected))}，实际 ${show(norm(actual as string[]))}`);
      }
    },
  };
}

export function report(): number {
  let failed = 0;
  let lastSuite = '';
  for (const item of results) {
    if (item.suite !== lastSuite) {
      console.log(`\n${item.suite}`);
      lastSuite = item.suite;
    }
    if (item.error === null) {
      console.log(`  ✓ ${item.name}`);
    } else {
      failed++;
      console.log(`  ✗ ${item.name}`);
      console.log(`      ${item.error.message}`);
    }
  }
  console.log(`\n${results.length - failed} passed, ${failed} failed, ${results.length} total`);
  return failed;
}
