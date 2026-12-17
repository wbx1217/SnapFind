/**
 * SnapFind 全量验收门禁（Node 实现；`tools/verify-all.sh` 只是它的薄包装）。
 *
 * 依次执行：
 *   [1/7] cargo test（Rust 单测）
 *   [2/7] cargo check --lib，项目 crate 的 warning 一律硬失败（依赖 warning 不阻塞）
 *   [3/7] 仅在 --native 时：交叉编译 arm64-v8a + x86_64 .so 并安装（tools/native-build.mjs）
 *   [4/7] .so 新鲜度：entry/libs 两个 ABI 的 mtime 必须不早于 native/src/**\/*.rs（及 Cargo.toml/lock/build.rs）
 *   [5/7] ArkTS domain-guard（纯净性 + 注册/覆盖完整性 + 纯逻辑单测）
 *   [6/7] N-API 静态契约检查（Rust ↔ entry d.ts ↔ dist d.ts ↔ SearchEngineBridge）
 *         + 负向自测（contract-check.selftest.mjs：返回类型/实参顺序/裸 #[napi] 变异必须被拒绝）
 *   [7/7] hvigorw assembleHap（DevEco Studio）
 *
 * 用法：
 *   node tools/verify-all.mjs              # 日常验收
 *   node tools/verify-all.mjs --native     # 改了 native/src/ 时先重编两个 ABI
 *
 * 走 bash 入口同样支持：bash tools/verify-all.sh [--native]
 */
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

const ROOT = path.resolve(import.meta.dirname, '..');
const NATIVE = path.join(ROOT, 'native');
const SRC = path.join(NATIVE, 'src');
const CACHE = path.join(ROOT, '.verify-artifacts');

let buildNative = false;
for (const arg of process.argv.slice(2)) {
  if (arg === '--native') {
    buildNative = true;
  } else {
    console.error(`Unknown arg: ${arg} (supported: --native)`);
    process.exit(2);
  }
}

function fail(message) {
  console.error(`\nGATE FAILED: ${message}`);
  process.exit(1);
}

function runStep(title, cmd, args, options = {}) {
  console.log(`\n=== ${title} ===`);
  const res = spawnSync(cmd, args, { cwd: ROOT, stdio: 'inherit', ...options });
  if (res.error) {
    fail(`无法启动 ${cmd}：${res.error.message}`);
  }
  return res.status === null ? 1 : res.status;
}

function requireStep(title, cmd, args, options = {}) {
  const code = runStep(title, cmd, args, options);
  if (code !== 0) {
    fail(`${title}（退出码 ${code}）`);
  }
}

function walkFiles(dir, suffix, out = []) {
  if (!fs.existsSync(dir)) {
    return out;
  }
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      walkFiles(full, suffix, out);
    } else if (entry.isFile() && entry.name.endsWith(suffix)) {
      out.push(full);
    }
  }
  return out;
}

// ---------------------------------------------------------------------------
// [1/7] Rust 单元测试
// ---------------------------------------------------------------------------
{
  const code = runStep('[1/7] Rust unit tests (cargo test)', 'cargo', [
    'test', '--manifest-path', path.join(NATIVE, 'Cargo.toml'),
  ]);
  if (code !== 0) {
    fail(`Rust 单测失败（退出码 ${code}）`);
  }
}

// ---------------------------------------------------------------------------
// [2/7] cargo check --lib：项目 crate 零 warning（解析 JSON 诊断，避免 -D warnings 卡外部依赖）
// ---------------------------------------------------------------------------
{
  const title = '[2/7] Rust lib check（项目 crate warning 硬失败）';
  console.log(`\n=== ${title} ===`);
  fs.mkdirSync(CACHE, { recursive: true });
  const jsonPath = path.join(CACHE, 'cargo-check.json');
  const cargoToml = fs.readFileSync(path.join(NATIVE, 'Cargo.toml'), 'utf8');
  const pkgMatch = /^name\s*=\s*"([^"]+)"/m.exec(cargoToml);
  const pkgName = pkgMatch ? pkgMatch[1] : 'filesearch';

  const fd = fs.openSync(jsonPath, 'w');
  let res;
  try {
    res = spawnSync(
      'cargo',
      ['check', '--manifest-path', path.join(NATIVE, 'Cargo.toml'), '--lib', '--message-format=json'],
      { cwd: ROOT, stdio: ['ignore', fd, 'inherit'] }
    );
  } finally {
    fs.closeSync(fd);
  }
  if (res.error) {
    fail(`无法启动 cargo：${res.error.message}`);
  }

  const projectWarnings = [];
  const errors = [];
  const dependencyWarnings = [];
  const raw = fs.existsSync(jsonPath) ? fs.readFileSync(jsonPath, 'utf8') : '';
  for (const line of raw.split(/\r?\n/)) {
    if (line.trim().length === 0) {
      continue;
    }
    let item;
    try {
      item = JSON.parse(line);
    } catch {
      continue;
    }
    if (item.reason !== 'compiler-message' || !item.message) {
      continue;
    }
    const msg = item.message;
    if (msg.level !== 'warning' && msg.level !== 'error') {
      continue;
    }
    const isProject = (item.target && item.target.name === pkgName) ||
      (typeof item.package_id === 'string' && item.package_id.includes(`#${pkgName}@`));
    if (msg.level === 'error') {
      errors.push(msg);
    } else if (isProject) {
      projectWarnings.push(msg);
    } else {
      dependencyWarnings.push(msg);
    }
  }

  // 把项目相关诊断重新渲染出来（JSON 模式下 cargo 不会把渲染结果写到 stderr）。
  for (const msg of [...errors, ...projectWarnings]) {
    process.stderr.write(`${msg.rendered || `${msg.level}: ${msg.message}\n`}\n`);
  }
  if (dependencyWarnings.length > 0) {
    console.log(`（忽略外部依赖 warning ${dependencyWarnings.length} 条）`);
  }

  if (res.status !== 0) {
    fail(`cargo check --lib 失败（退出码 ${res.status === null ? 'signal' : res.status}）`);
  }
  if (projectWarnings.length > 0) {
    fail(`项目 crate ${pkgName} 有 ${projectWarnings.length} 个 warning（cargo check --lib 要求零 warning）`);
  }
  console.log(`cargo check --lib passed：项目 crate ${pkgName} 0 warning`);
}

// ---------------------------------------------------------------------------
// [3/7] 可选：重编两个 ABI 的 .so
// ---------------------------------------------------------------------------
if (buildNative) {
  const code = runStep(
    '[3/7] OHOS native cross-compile（arm64-v8a + x86_64，安装并校验契约）',
    process.execPath,
    [path.join(ROOT, 'tools', 'native-build.mjs')]
  );
  if (code !== 0) {
    fail(`native 交叉编译失败（退出码 ${code}）`);
  }
} else {
  console.log('\n=== [3/7] OHOS native cross-compile（跳过：未传 --native） ===');
}

// ---------------------------------------------------------------------------
// [4/7] .so 新鲜度：两个 ABI 都必须不早于 native 源码
// ---------------------------------------------------------------------------
{
  console.log('\n=== [4/7] .so 新鲜度（entry/libs vs native/src/*.rs） ===');
  const sourceFiles = walkFiles(SRC, '.rs');
  for (const extra of ['Cargo.toml', 'Cargo.lock', 'build.rs']) {
    const p = path.join(NATIVE, extra);
    if (fs.existsSync(p)) {
      sourceFiles.push(p);
    }
  }
  if (sourceFiles.length === 0) {
    fail('未找到任何 native 源码文件，无法判断 .so 新鲜度');
  }
  let newest = { mtimeMs: -1, file: '' };
  for (const file of sourceFiles) {
    const mtimeMs = fs.statSync(file).mtimeMs;
    if (mtimeMs > newest.mtimeMs) {
      newest = { mtimeMs, file };
    }
  }

  const targets = ['arm64-v8a', 'x86_64'].map((arch) => ({
    arch,
    file: path.join(ROOT, 'entry', 'libs', arch, 'libfilesearch.so'),
  }));
  const missing = targets.filter((t) => !fs.existsSync(t.file) || fs.statSync(t.file).size === 0);
  if (missing.length > 0) {
    fail(`缺少引擎产物：${missing.map((t) => path.relative(ROOT, t.file)).join(', ')}；请运行 --native 重编`);
  }

  const stale = [];
  for (const target of targets) {
    const soMtime = fs.statSync(target.file).mtimeMs;
    console.log(
      `  ${target.arch}: .so=${new Date(soMtime).toISOString()}，` +
      `最新源码=${path.relative(ROOT, newest.file)} @ ${new Date(newest.mtimeMs).toISOString()}`
    );
    if (soMtime < newest.mtimeMs) {
      stale.push(target.arch);
    }
  }
  if (stale.length > 0) {
    fail(
      `libfilesearch.so 过期（${stale.join(', ')}）：native 源码比产物新。` +
      '请加 --native 重新交叉编译 arm64-v8a + x86_64（或先运行 native/build-ohos.sh）。'
    );
  }
  console.log('  .so 新鲜度 OK（两个 ABI 均不早于 native 源码）');
}

// ---------------------------------------------------------------------------
// [5/7] ArkTS domain-guard
// ---------------------------------------------------------------------------
requireStep('[5/7] ArkTS domain-guard（纯净性 + 注册/覆盖完整性 + 纯逻辑单测）', process.execPath, [
  path.join(ROOT, 'tools', 'domain-guard', 'run.mjs'),
]);

// ---------------------------------------------------------------------------
// [6/7] N-API 静态契约检查 + 负向自测（防止门禁自身退化成盲区）
// ---------------------------------------------------------------------------
requireStep('[6/7] N-API 静态契约检查（tools/contract-check.mjs）', process.execPath, [
  path.join(ROOT, 'tools', 'contract-check.mjs'),
]);
requireStep('[6/7] N-API 契约负向自测（tools/contract-check.selftest.mjs）', process.execPath, [
  path.join(ROOT, 'tools', 'contract-check.selftest.mjs'),
]);

// ---------------------------------------------------------------------------
// [7/7] HarmonyOS HAP 构建（DevEco Studio hvigorw）
// ---------------------------------------------------------------------------
{
  console.log('\n=== [7/7] HarmonyOS HAP build + ohosTest compile (hvigorw assembleHap) ===');
  const defaultDevEcoRoot = process.platform === 'win32'
    ? 'D:\\Program Files\\Huawei\\DevEco Studio'
    : '/d/Program Files/Huawei/DevEco Studio';
  const devecoRoot = process.env.DEVECO_ROOT || defaultDevEcoRoot;
  const nodeCandidates = [
    path.join(devecoRoot, 'tools', 'node', 'node.exe'),
    path.join(devecoRoot, 'tools', 'node', 'bin', 'node'),
  ];
  const devecoNode = nodeCandidates.find((p) => fs.existsSync(p));
  const hvigorwJs = path.join(devecoRoot, 'tools', 'hvigor', 'bin', 'hvigorw.js');
  if (!devecoNode || !fs.existsSync(hvigorwJs)) {
    console.error(
      `ERROR: DevEco Studio node/hvigorw not found under ${devecoRoot} ` +
      `(expected ${path.join('tools', 'node', 'node.exe')} and ${path.join('tools', 'hvigor', 'bin', 'hvigorw.js')})。` +
      '请设置 DEVECO_ROOT 指向 DevEco Studio 安装目录。'
    );
    process.exit(1);
  }

  const env = {
    ...process.env,
    DEVECO_SDK_HOME: process.env.DEVECO_SDK_HOME || path.join(devecoRoot, 'sdk'),
  };
  const jbrBin = path.join(devecoRoot, 'jbr', 'bin');
  if (fs.existsSync(jbrBin)) {
    // 某些 Windows 启动方式下 process.env 只有 `Path` 没有 `PATH`；
    // 需要取二者之一作为基线，否则会把 PATH 截成仅 jbr，导致 es2abc 找不到 cmd.exe。
    const basePath = process.env.PATH || process.env.Path || '';
    env.PATH = `${jbrBin}${path.delimiter}${basePath}`;
    // Windows 环境变量键大小写不敏感，但 Node spread 可能只带原始 `Path`；
    // 同步写回 `Path`，hvigor 的 es2abc 子进程才能真正继承到 Java/cmd.exe 所需 PATH。
    env.Path = env.PATH;
  }
  if (!env.ComSpec && process.platform === 'win32') {
    const comSpec = path.join(process.env.SystemRoot || 'C:\\Windows', 'System32', 'cmd.exe');
    if (fs.existsSync(comSpec)) {
      env.ComSpec = comSpec;
    }
  }

  const res = spawnSync(
    devecoNode,
    [hvigorwJs, 'assembleHap', '--mode', 'module', '-p', 'product=default', '--no-daemon'],
    { cwd: ROOT, env, stdio: 'inherit' }
  );
  if (res.error) {
    fail(`无法启动 DevEco hvigorw：${res.error.message}`);
  }
  if (res.status !== 0) {
    fail(`HAP 构建失败（退出码 ${res.status === null ? 'signal' : res.status}）`);
  }

  // 组装测试 HAP 会把 entry/src/ohosTest 下的 Hypium 用例一并做 ArkTS 编译；
  // 不能运行（需真机/模拟器），但能防止测试文件与生产 API 失配却无人发现。
  console.log('\n--- ohosTest target compile ---');
  const testRes = spawnSync(
    devecoNode,
    [hvigorwJs, '--mode', 'module', '-p', 'module=entry@ohosTest', '-p', 'product=default', 'assembleHap', '--no-daemon'],
    { cwd: ROOT, env, stdio: 'inherit' }
  );
  if (testRes.error) {
    fail(`无法启动 DevEco hvigorw（ohosTest）：${testRes.error.message}`);
  }
  if (testRes.status !== 0) {
    fail(`ohosTest 测试目标编译失败（退出码 ${testRes.status === null ? 'signal' : testRes.status}）`);
  }
}

console.log('\nALL VERIFICATION GATES PASSED.');
