import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

const here = import.meta.dirname;
const root = path.resolve(here, '../..');
const SRC = path.join(root, 'entry/src/main/ets');
const BUILD = path.join(here, '.build');
const CASES = path.join(here, 'cases');

// ---- Node 版本门槛 ----
// 本脚本与用例使用 `import.meta.dirname` 与 Node 原生 TS 类型擦除（直接 import .ts）。
// 22.6 起需显式 --experimental-strip-types；22.18+ / 23.6+ 默认开启。当前验证版本 v24.14.0。
function checkNodeVersion() {
  const parts = process.versions.node.split('.').map((n) => Number.parseInt(n, 10));
  const major = parts[0];
  const minor = parts[1];
  const flagOn = process.execArgv.some((arg) =>
    arg.includes('strip-types') || arg.includes('transform-types'));
  if (major < 22 || (major === 22 && minor < 6)) {
    console.error(`[guard] 需要 Node.js >= 22.6（已验证 v24.14.0），当前为 ${process.versions.node}`);
    process.exit(1);
  }
  if (!flagOn && ((major === 22 && minor < 18) || (major === 23 && minor < 6))) {
    console.error(
      `[guard] Node ${process.versions.node} 需显式加 --experimental-strip-types 才能直接 import .ts；` +
      '建议升级到 Node 24 LTS（已验证 v24.14.0）'
    );
    process.exit(1);
  }
}
checkNodeVersion();

execFileSync(process.execPath, [path.join(here, 'build.mjs')], { stdio: 'inherit' });

const SUITES = [
  'selection', 'scanconfig', 'excludepolicy', 'selectiondiff', 'treestate', 'rootexpansion',
  'resultmerge', 'extfilter', 'formatduration', 'formatmtime', 'formatsize', 'treemapviewport',
  'querytokens', 'similarlist', 'searchseqgate', 'quicklauncherpolicy', 'quicksessionstate',
  'recentsearchhistory', 'multiselectmodel', 'highlightutils',
];

function stripComments(source) {
  return source
    .replace(/\/\*[\s\S]*?\*\//g, '')
    .replace(/(^|[^:\\])\/\/[^\n]*/g, '$1');
}

function importSpecs(source) {
  const clean = stripComments(source);
  const specs = [];
  const re = /\b(?:from|import)\s*\(?\s*['"]([^'"]+)['"]/g;
  let match;
  while ((match = re.exec(clean)) !== null) {
    specs.push(match[1]);
  }
  return specs;
}

// ---- 用例注册完整性：cases/*.test.ts 与 SUITES 必须完全对齐 ----
const integrityErrors = [];
const caseFiles = fs.existsSync(CASES)
  ? fs.readdirSync(CASES).filter((f) => f.endsWith('.test.ts')).sort()
  : [];

for (const name of SUITES) {
  if (!caseFiles.includes(`${name}.test.ts`)) {
    integrityErrors.push(`[suite] SUITES 登记了 ${name}，但缺少 cases/${name}.test.ts`);
  }
}
for (const file of caseFiles) {
  const name = file.replace(/\.test\.ts$/, '');
  if (!SUITES.includes(name)) {
    integrityErrors.push(`[suite] cases/${file} 未登记在 run.mjs 的 SUITES`);
  }
}

// ---- 每个 seed 必须被至少一个用例直接/间接引用（类型文件除外） ----
const reachable = new Set();
function scanBuiltFile(absFile) {
  if (reachable.has(absFile) || !fs.existsSync(absFile)) {
    return;
  }
  reachable.add(absFile);
  const source = fs.readFileSync(absFile, 'utf8');
  for (const spec of importSpecs(source)) {
    if (!spec.startsWith('.')) {
      continue;
    }
    const target = path.resolve(path.dirname(absFile), spec);
    if (target.startsWith(BUILD + path.sep)) {
      scanBuiltFile(target);
    }
  }
}

for (const file of caseFiles) {
  const source = fs.readFileSync(path.join(CASES, file), 'utf8');
  for (const spec of importSpecs(source)) {
    if (!spec.startsWith('.')) {
      continue;
    }
    const target = path.resolve(CASES, spec);
    if (target.startsWith(BUILD + path.sep)) {
      scanBuiltFile(target);
    }
  }
}

function hasRuntimeExports(builtSource) {
  return /export\s+(?:declare\s+)?(?:abstract\s+)?(?:class|function|const|let|var|enum)\b/.test(builtSource) ||
    /export\s+default\b/.test(builtSource);
}

const seeds = fs.existsSync(BUILD)
  ? fs.readdirSync(BUILD, { recursive: true })
    .filter((f) => typeof f === 'string' && f.endsWith('.ts'))
    .map((f) => path.join(BUILD, f))
  : [];

for (const abs of seeds) {
  const rel = path.relative(BUILD, abs).replace(/\\/g, '/').replace(/\.ts$/, '.ets');
  const isDomain = rel.startsWith('domain/');
  const runtime = hasRuntimeExports(fs.readFileSync(abs, 'utf8'));
  if (!runtime && !isDomain) {
    continue;
  }
  if (!reachable.has(abs)) {
    integrityErrors.push(
      `[未覆盖] ${rel} ${isDomain ? '没有任何用例直接/间接引用' : '（有运行时导出）没有被任何用例引用'}`
    );
  }
}

for (const name of SUITES) {
  await import(`file:///${path.join(CASES, `${name}.test.ts`).replace(/\\/g, '/')}`);
}

const { report } = await import(`file:///${path.join(here, 'harness.ts').replace(/\\/g, '/')}`);
const failed = report();

if (integrityErrors.length > 0) {
  console.error(`\n[guard] 用例注册/覆盖完整性检查失败 ${integrityErrors.length} 项：`);
  for (const item of integrityErrors) {
    console.error(`         - ${item}`);
  }
} else {
  console.log(
    `\n[guard] 完整性通过：${SUITES.length} 个 suite 与 cases/ 一一对应，` +
    `${seeds.length} 个纯逻辑产出文件均被用例引用`
  );
}

process.exit(failed === 0 && integrityErrors.length === 0 ? 0 : 1);
