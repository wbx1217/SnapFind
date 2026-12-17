/**
 * 把 domain 层从 .ets 收集成 node 可执行的 .ts。
 *
 * 做法是按 import 依赖闭包收集：从 seed 文件出发，只跟随相对路径的 import，
 * 遇到 @ohos / @kit 这类平台模块立即跳过（说明这个文件不属于纯逻辑层）。
 * 因此这份脚本顺带就是一个"domain 层是否真的纯净"的检查器：如果不小心在
 * domain 里 import 了 preferences / fs，对应文件不会被收集，测试会直接报模块找不到，
 * 而不是等到装机才发现分层被破坏。
 */
import fs from 'node:fs';
import path from 'node:path';

const ROOT = path.resolve(import.meta.dirname, '../..');
const SRC = path.join(ROOT, 'entry/src/main/ets');
const OUT = path.join(import.meta.dirname, '.build');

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
  'domain/HotkeyRecorder.ets',
  'domain/RecentSearchHistory.ets',
  'domain/MultiSelectModel.ets',
  'common/util/FormatUtils.ets',
  'common/util/HighlightUtils.ets',
];

const collected = new Map();
const skipped = new Set();

function resolveLocal(fromFile, spec) {
  const base = path.resolve(path.dirname(fromFile), spec);
  for (const ext of ['.ets', '.ts', '.d.ts']) {
    if (fs.existsSync(base + ext)) {
      return base + ext;
    }
  }
  return null;
}

function visit(file) {
  if (collected.has(file)) {
    return;
  }
  collected.set(file, fs.readFileSync(file, 'utf8'));

  const re = /(?:from|import)\s+['"](\.[^'"]+)['"]/g;
  let match;
  while ((match = re.exec(collected.get(file))) !== null) {
    const target = resolveLocal(file, match[1]);
    if (target === null) {
      skipped.add(`${path.relative(SRC, file)} -> ${match[1]}`);
      continue;
    }
    visit(target);
  }
}

for (const seed of SEEDS) {
  visit(path.join(SRC, seed));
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
  const rel = path.relative(SRC, file).replace(/\.ets$/, '.ts');
  const outFile = path.join(OUT, rel);
  fs.mkdirSync(path.dirname(outFile), { recursive: true });
  fs.writeFileSync(outFile, rewrite(raw));
}

if (skipped.size > 0) {
  console.log(`[guard] 跳过非本地依赖 ${skipped.size} 处：`);
  for (const item of skipped) {
    console.log(`         ${item}`);
  }
}
console.log(`[guard] 收集 ${collected.size} 个 domain 文件`);
