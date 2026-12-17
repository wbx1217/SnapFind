/**
 * 把纯逻辑层（domain/*.ets 及其依赖的 common/{util,constants,model}）从 .ets 收集成 node 可执行的 .ts。
 *
 * 这个脚本同时是「domain 层纯净性 + 注册完整性」的硬门禁：
 * - entry/src/main/ets/domain/ 下每一个 .ets 都必须显式登记在 SEEDS，漏登记直接失败；
 * - SEEDS 不允许指向不存在的文件（删除/改名后必须同步清理）；
 * - 收集中遇到任何非相对 import（@kit.* / @ohos.* / 第三方包）立即失败，不再静默跳过；
 * - 任何解析不到、或指向纯逻辑目录之外（data/viewmodel/components/pages/...）的相对 import 也立即失败。
 *
 * 这样一旦有人在 domain 里 import preferences / fs 或 data 层，build 当场退出非零，
 * 而不是悄悄少收集一个文件、让「domain 零平台依赖」的护栏形同虚设。
 */
import fs from 'node:fs';
import path from 'node:path';

const ROOT = path.resolve(import.meta.dirname, '../..');
const SRC = path.join(ROOT, 'entry/src/main/ets');
const DOMAIN_DIR = path.join(SRC, 'domain');
const OUT = path.join(import.meta.dirname, '.build');

/** 允许被纯逻辑层引用/测试的源码根（相对 entry/src/main/ets）。 */
const PURE_ROOTS = ['domain/', 'common/util/', 'common/constants/', 'common/model/'];

const SEEDS = [
  'domain/SelectionModel.ets',
  'domain/ScanConfig.ets',
  'domain/ExcludePolicy.ets',
  'domain/SelectionDiff.ets',
  'domain/TreeState.ets',
  'domain/RootExpansion.ets',
  'domain/ResultMerge.ets',
  'domain/ExtFilter.ets',
  'domain/ExtTable.ets',
  'domain/TreemapViewport.ets',
  'domain/QueryTokens.ets',
  'domain/SimilarListModel.ets',
  'domain/SearchSeqGate.ets',
  'domain/QuickLauncherPolicy.ets',
  'domain/QuickSessionState.ets',
  'domain/RecentSearchHistory.ets',
  'domain/MultiSelectModel.ets',
  'common/util/FormatUtils.ets',
  'common/util/HighlightUtils.ets',
];

const errors = [];

function relOf(file) {
  return path.relative(SRC, file).replace(/\\/g, '/');
}

function isPureRel(rel) {
  return PURE_ROOTS.some((root) => rel.startsWith(root));
}

/** 去掉注释，避免文档注释里示例代码中的 import 被误判。 */
function stripComments(source) {
  return source
    .replace(/\/\*[\s\S]*?\*\//g, '')
    .replace(/(^|[^:\\])\/\/[^\n]*/g, '$1');
}

/** 提取所有 import/export 来源（含 `import 'x'`、`import('x')`、`export ... from 'x'`）。 */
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

// ---- 1. 注册完整性：domain 文件集合 与 SEEDS 必须完全对齐 ----
const domainFiles = fs.existsSync(DOMAIN_DIR)
  ? fs.readdirSync(DOMAIN_DIR, { withFileTypes: true })
    .filter((entry) => entry.isFile() && entry.name.endsWith('.ets'))
    .map((entry) => `domain/${entry.name}`)
    .sort()
  : [];

const seedSet = new Set(SEEDS);
if (seedSet.size !== SEEDS.length) {
  errors.push('[重复 seed] SEEDS 中存在重复条目');
}
for (const file of domainFiles) {
  if (!seedSet.has(file)) {
    errors.push(`[未注册] ${file} 未列入 tools/domain-guard/build.mjs 的 SEEDS`);
  }
}
for (const seed of SEEDS) {
  if (!fs.existsSync(path.join(SRC, seed))) {
    errors.push(`[失效 seed] ${seed} 不存在（文件已删除或改名，请同步 build.mjs SEEDS 与 run.mjs SUITES）`);
  }
}

// ---- 2. 依赖闭包收集 + 纯净性校验 ----
const collected = new Map();

function resolveLocal(fromFile, spec) {
  const base = path.resolve(path.dirname(fromFile), spec);
  if (fs.existsSync(base) && fs.statSync(base).isFile()) {
    return base;
  }
  for (const ext of ['.ets', '.ts', '.d.ts']) {
    if (fs.existsSync(base + ext)) {
      return base + ext;
    }
  }
  return null;
}

function visit(file, importedFrom) {
  if (collected.has(file)) {
    return;
  }
  const rel = relOf(file);
  if (!file.startsWith(SRC + path.sep)) {
    errors.push(`[越层引用] ${importedFrom} 引用了源码树之外的文件 ${file}`);
    return;
  }
  if (!isPureRel(rel)) {
    errors.push(`[越层引用] ${importedFrom} 引用了纯逻辑层之外的文件 ${rel}`);
    return;
  }
  if (!fs.existsSync(file)) {
    errors.push(`[无法解析] ${importedFrom} -> ${rel}`);
    return;
  }

  const raw = fs.readFileSync(file, 'utf8');
  collected.set(file, raw);

  for (const spec of importSpecs(raw)) {
    if (!spec.startsWith('.')) {
      errors.push(`[平台/外部依赖] ${rel} 引用了 ${spec}（domain 必须零 @kit/@ohos/第三方依赖）`);
      continue;
    }
    const target = resolveLocal(file, spec);
    if (target === null) {
      errors.push(`[无法解析] ${rel} -> ${spec}`);
      continue;
    }
    visit(target, rel);
  }
}

for (const seed of SEEDS) {
  visit(path.join(SRC, seed), `SEED(${seed})`);
}

if (errors.length > 0) {
  console.error(`[guard] 纯净性/完整性检查失败 ${errors.length} 项：`);
  for (const item of errors) {
    console.error(`         - ${item}`);
  }
  process.exit(1);
}

// node 的类型擦除只删声明、不动 import 列表，所以 interface / type 名必须从
// import 里剔出去，否则运行时会报 "does not provide an export named"。
const typeNames = new Set();
for (const raw of collected.values()) {
  const re = /export\s+(?:declare\s+)?(?:interface|type)\s+(\w+)/g;
  let match;
  while ((match = re.exec(raw)) !== null) {
    typeNames.add(match[1]);
  }
}

function rewrite(raw) {
  // node 的 ESM 解析要求显式扩展名，而 ArkTS 源码里不写，这里补上。
  const withExt = raw.replace(
    /((?:from|import)\s+['"])(\.[^'"]+)(['"])/g,
    (_full, head, spec, tail) => `${head}${spec}.ts${tail}`
  );
  return withExt.replace(
    /import\s*\{([^}]*)\}\s*from\s*(['"])([^'"]+)\2\s*;?/g,
    (full, names, quote, spec) => {
      const kept = names
        .split(',')
        .map((item) => item.trim())
        .filter((item) => item.length > 0)
        .filter((item) => !typeNames.has(item.replace(/^type\s+/, '')));
      if (kept.length === 0) {
        return '';
      }
      return `import { ${kept.join(', ')} } from ${quote}${spec}${quote};`;
    }
  );
}

fs.rmSync(OUT, { recursive: true, force: true });

for (const [file, raw] of collected) {
  const rel = relOf(file).replace(/\.ets$/, '.ts');
  const outFile = path.join(OUT, rel);
  fs.mkdirSync(path.dirname(outFile), { recursive: true });
  fs.writeFileSync(outFile, rewrite(raw));
}

console.log(
  `[guard] 收集 ${collected.size} 个纯逻辑文件（${domainFiles.length} 个 domain 文件全部注册，零平台/外部依赖）`
);
