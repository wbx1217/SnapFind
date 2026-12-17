/**
 * `tools/contract-check.mjs` 的负向自测（mutation fixtures）。
 *
 * 背景：2026-12-17 复审发现契约门禁的几处漏检——
 *   1. `Result<AsyncTask<T>>` / `Result<Vec<T>>` 的返回类型未比较；
 *   2. 桥接层只比对 `engine.<fn>` 名字，实参顺序/省略不可见；
 *   3. 解析器只认 `#[napi(js_name = "...")]`，裸 `#[napi]` 自由函数不可见。
 * 本脚本把真实契约文件复制到 fixture 目录，逐项注入上述变异，要求人工构造的 "正确基线"
 * 通过、每个变异都被 contract-check 以非零退出码拒绝，防止将来又把检查写回成盲区。
 *
 * 运行：node tools/contract-check.selftest.mjs
 * 不修改仓库源文件；fixture 位于 `.verify-artifacts/contract-selftest/`（已 gitignore）。
 */
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';

const REPO_ROOT = path.resolve(import.meta.dirname, '..');
const CONTRACT = path.join(import.meta.dirname, 'contract-check.mjs');
const FIXTURE = path.join(REPO_ROOT, '.verify-artifacts', 'contract-selftest');

const PATHS = {
  rust: 'native/src/napi_api.rs',
  entry: 'entry/src/main/cpp/types/libfilesearch/index.d.ts',
  dist: 'native/dist/index.d.ts',
  bridge: 'entry/src/main/ets/data/native/SearchEngineBridge.ets',
};

const distPresent = fs.existsSync(path.join(REPO_ROOT, PATHS.dist));
const baseline = {
  rust: fs.readFileSync(path.join(REPO_ROOT, PATHS.rust), 'utf8'),
  entry: fs.readFileSync(path.join(REPO_ROOT, PATHS.entry), 'utf8'),
  dist: distPresent ? fs.readFileSync(path.join(REPO_ROOT, PATHS.dist), 'utf8') : null,
  bridge: fs.readFileSync(path.join(REPO_ROOT, PATHS.bridge), 'utf8'),
};

fs.rmSync(FIXTURE, { recursive: true, force: true });
fs.mkdirSync(FIXTURE, { recursive: true });

let passed = 0;
let failed = 0;

function writeFixture(files) {
  for (const key of Object.keys(PATHS)) {
    const target = path.join(FIXTURE, PATHS[key]);
    const content = files[key];
    if (content === null || content === undefined) {
      fs.rmSync(target, { force: true });
      continue;
    }
    fs.mkdirSync(path.dirname(target), { recursive: true });
    fs.writeFileSync(target, content, 'utf8');
  }
}

function runContract(files) {
  writeFixture(files);
  const logPath = path.join(FIXTURE, '.contract-selftest-output.log');
  const fd = fs.openSync(logPath, 'w');
  // 用文件 fd 收集 stdout/stderr（不依赖管道），在受限 Windows 沙箱下也可用。
  const result = spawnSync(process.execPath, [CONTRACT, '--root', FIXTURE], {
    stdio: ['ignore', fd, fd],
    encoding: 'utf8',
  });
  fs.closeSync(fd);
  const output = fs.readFileSync(logPath, 'utf8');
  return { status: result.status, output, error: result.error };
}

function record(name, ok, detail) {
  if (ok) {
    passed += 1;
    console.log(`  ✓ ${name}`);
  } else {
    failed += 1;
    console.error(`  ✗ ${name}`);
    if (detail) {
      console.error(detail.split('\n').map((line) => `      ${line}`).join('\n'));
    }
  }
}

function expectPass(name, files) {
  const r = runContract(files);
  record(name, r.status === 0, `status=${r.status}\n${r.output}`);
}

function expectFail(name, files, pattern) {
  const r = runContract(files);
  const ok = r.status !== 0 && pattern.test(r.output);
  record(name, ok, `status=${r.status}，期望匹配 ${pattern}\n${r.output}`);
}

function mustReplaceOnce(source, search, replacement, label) {
  const first = source.indexOf(search);
  if (first < 0) {
    throw new Error(`自测夹具构建失败（${label}）：找不到片段 ${JSON.stringify(search)}`);
  }
  if (source.indexOf(search, first + search.length) >= 0) {
    throw new Error(`自测夹具构建失败（${label}）：片段出现多次 ${JSON.stringify(search)}`);
  }
  return source.slice(0, first) + replacement + source.slice(first + search.length);
}

function mustReplaceReturn(source, fnName, newReturn, label) {
  const re = new RegExp(`(export\\s+(?:declare\\s+)?function\\s+${fnName}\\s*\\([\\s\\S]*?\\)\\s*:\\s*)([^;\\n]+)`);
  const m = re.exec(source);
  if (!m) {
    throw new Error(`自测夹具构建失败（${label}）：找不到函数 ${fnName} 的命名导出声明`);
  }
  const replaced = source.slice(0, m.index) + m[1] + newReturn + source.slice(m.index + m[0].length);
  return replaced;
}

function mustReplaceDefaultReturn(source, fnName, newReturn, label) {
  const marker = 'declare const engine';
  const start = source.indexOf(marker);
  if (start < 0) {
    throw new Error(`自测夹具构建失败（${label}）：找不到 declare const engine`);
  }
  const head = source.slice(0, start);
  const tail = source.slice(start);
  const re = new RegExp(`(\\b${fnName}\\s*\\([\\s\\S]*?\\)\\s*:\\s*)([^;\\n]+)`);
  const m = re.exec(tail);
  if (!m) {
    throw new Error(`自测夹具构建失败（${label}）：找不到默认导出方法 ${fnName} 的声明`);
  }
  return head + tail.slice(0, m.index) + m[1] + newReturn + tail.slice(m.index + m[0].length);
}

const withChange = (key, value) => ({ ...baseline, [key]: value });

try {
  console.log('[contract-selftest] 基线');
  expectPass('正确基线全部通过', baseline);
  if (!distPresent) {
    console.log('  - native/dist/index.d.ts 不存在：跳过 dist 专属变异（entry/bridge/Rust 变异仍执行）');
  }

  console.log('[contract-selftest] 返回类型（Result / AsyncTask / Vec 解包）');
  expectFail(
    'entry searchAsync: Promise<SearchResult> → Promise<SearchHit> 必须失败',
    withChange('entry', mustReplaceReturn(baseline.entry, 'searchAsync', 'Promise<SearchHit>', 'entry searchAsync')),
    /导出函数 searchAsync（entry） 返回类型不一致/,
  );
  expectFail(
    'entry refreshDir: Promise<boolean> → Promise<string> 必须失败',
    withChange('entry', mustReplaceReturn(baseline.entry, 'refreshDir', 'Promise<string>', 'entry refreshDir')),
    /导出函数 refreshDir（entry） 返回类型不一致/,
  );
  expectFail(
    'entry listSubdirs: DirNode[] → string[] 必须失败',
    withChange('entry', mustReplaceReturn(baseline.entry, 'listSubdirs', 'string[]', 'entry listSubdirs')),
    /导出函数 listSubdirs（entry） 返回类型不一致/,
  );
  expectFail(
    'entry 默认导出 engine.searchAsync 返回 Promise<SearchHit> 必须失败',
    withChange('entry', mustReplaceDefaultReturn(baseline.entry, 'searchAsync', 'Promise<SearchHit>', 'default searchAsync')),
    /entry 默认导出 engine\.searchAsync 返回类型不一致/,
  );
  {
    const entryBoth = mustReplaceDefaultReturn(
      mustReplaceReturn(baseline.entry, 'searchAsync', 'Promise<SearchHit>', 'both searchAsync'),
      'searchAsync',
      'Promise<SearchHit>',
      'both searchAsync default',
    );
    expectFail(
      'entry 命名导出与默认导出同时把 searchAsync 改为 Promise<SearchHit> 必须失败',
      withChange('entry', entryBoth),
      /导出函数 searchAsync（entry） 返回类型不一致/,
    );
  }
  if (distPresent) {
    expectFail(
      'dist searchAsync: Promise<JsSearchResult> → Promise<JsSearchHit> 必须失败',
      withChange('dist', mustReplaceReturn(baseline.dist, 'searchAsync', 'Promise<JsSearchHit>', 'dist searchAsync')),
      /导出函数 searchAsync（dist） 返回类型不一致/,
    );
  }
  expectFail(
    'Rust SearchTask.JsValue → JsSearchHit 时 searchAsync 期望返回类型必须随之失败',
    withChange('rust', mustReplaceOnce(
      baseline.rust,
      '    type JsValue = JsSearchResult;',
      '    type JsValue = JsSearchHit;',
      'SearchTask JsValue',
    )),
    /导出函数 searchAsync（entry） 返回类型不一致/,
  );

  console.log('[contract-selftest] 桥接层实参顺序 / 省略');
  expectFail(
    'engine.searchAsync 第 7/8 实参 mode ↔ utcOffsetSec 互换必须失败',
    withChange('bridge', mustReplaceOnce(
      baseline.bridge,
      '      mode,\n      utcOffsetSec,',
      '      utcOffsetSec,\n      mode,',
      'bridge swap mode/utcOffsetSec',
    )),
    /engine\.searchAsync 第 [78] 个实参不匹配/,
  );
  expectFail(
    'engine.searchAsync 省略 searchLane（9 个实参）必须失败',
    withChange('bridge', mustReplaceOnce(
      baseline.bridge,
      '      searchSeq,\n      searchLane\n    );',
      '      searchSeq\n    );',
      'bridge drop searchLane',
    )),
    /engine\.searchAsync 调用参数个数不一致/,
  );

  console.log('[contract-selftest] 裸 #[napi] 自由函数识别');
  expectPass(
    'Rust trimMemory 改用裸 #[napi]（默认 camelCase）仍应通过',
    withChange('rust', mustReplaceOnce(
      baseline.rust,
      '#[napi(js_name = "trimMemory", catch_unwind)]',
      '#[napi]',
      'bare napi trimMemory',
    )),
  );
  expectPass(
    'js_name 位于 catch_unwind 之后（#[napi(catch_unwind, js_name = "trimMemory")]）仍应通过',
    withChange('rust', mustReplaceOnce(
      baseline.rust,
      '#[napi(js_name = "trimMemory", catch_unwind)]',
      '#[napi(catch_unwind, js_name = "trimMemory")]',
      'js_name after catch_unwind',
    )),
  );
  if (distPresent) {
    const rustBare = mustReplaceOnce(
      baseline.rust,
      '#[napi(js_name = "trimMemory", catch_unwind)]',
      '#[napi]',
      'bare napi trimMemory + stale dist',
    );
    const distStale = mustReplaceOnce(
      baseline.dist,
      'export declare function trimMemory(): void\n',
      '',
      'remove trimMemory from dist',
    );
    expectFail(
      '裸 #[napi] fn trim_memory 可见：dist 删除 trimMemory 后报缺少导出（不是被解析器忽略）',
      { ...baseline, rust: rustBare, dist: distStale },
      /native\/dist\/index\.d\.ts 缺少导出：trimMemory/,
    );
  }
} catch (error) {
  failed += 1;
  console.error(`  ✗ 自测执行异常：${error instanceof Error ? error.message : String(error)}`);
} finally {
  fs.rmSync(FIXTURE, { recursive: true, force: true });
}

console.log(`\n[contract-selftest] ${passed} passed, ${failed} failed`);
process.exit(failed === 0 ? 0 : 1);
