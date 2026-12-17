/**
 * 构建 Rust N-API 引擎（arm64-v8a + x86_64）并安装到 entry/libs/。
 *
 * 由 `native/build-ohos.sh` 与 `tools/verify-all.mjs --native` 共同调用。
 * 用 Node 实现而不是把 ohrs / cp 写在 bash 里，原因：
 *   - 两个 ABI 必须都产出、都安装、内容一致，缺任何一个都硬失败（旧脚本只 WARN）；
 *   - 安装完成后直接调用 `tools/contract-check.mjs` 核对 N-API 契约；
 *   - Windows 上不依赖 Git Bash 的管道（sandbox 下 Git Bash 偶发 signal pipe 失败）。
 *
 * 用法：node tools/native-build.mjs
 * 环境变量：OHOS_NDK_HOME（可选，默认自动探测 DevEco Studio Native SDK）
 */
import { spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const ROOT = path.resolve(import.meta.dirname, '..');
const NATIVE = path.join(ROOT, 'native');
const DIST = path.join(NATIVE, 'dist');
const LIBS = path.join(ROOT, 'entry', 'libs');

// 只接受无参数调用；拼写错误/未知参数必须立即失败，而不是静默触发一整轮重编。
const unknownArgs = process.argv.slice(2);
if (unknownArgs.length > 0) {
  console.error(`Unknown argument(s): ${unknownArgs.join(' ')} (native-build takes no arguments)`);
  process.exit(2);
}

/** ohrs 的 `-a` 参数 → 产物目录 / entry/libs 架构目录。 */
const ARCHES = [
  { ohrsArch: 'arm64', dir: 'arm64-v8a' },
  { ohrsArch: 'x86_64', dir: 'x86_64' },
];

function fail(message) {
  console.error(`ERROR: ${message}`);
  process.exit(1);
}

function sha256(file) {
  return crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
}

function detectNdkHome() {
  if (process.env.OHOS_NDK_HOME) {
    return process.env.OHOS_NDK_HOME;
  }
  const home = os.homedir();
  const devecoRoots = [
    process.env.DEVECO_ROOT,
    'D:/Program Files/Huawei/DevEco Studio',
    'C:/Program Files/Huawei/DevEco Studio',
  ].filter(Boolean);
  const candidates = [
    ...devecoRoots.map((root) => path.join(root, 'sdk', 'default', 'openharmony')),
    path.join(home, 'AppData', 'Local', 'Huawei', 'Sdk', 'default', 'openharmony'),
  ];
  for (const candidate of candidates) {
    if (fs.existsSync(path.join(candidate, 'native', 'llvm'))) {
      return candidate;
    }
  }
  return '';
}

function runOrFail(title, cmd, args, options = {}) {
  console.log(`\n${title}`);
  const res = spawnSync(cmd, args, { cwd: ROOT, stdio: 'inherit', ...options });
  if (res.error) {
    fail(`无法执行 ${cmd}：${res.error.message}`);
  }
  if (res.status !== 0) {
    fail(`${title} 失败（退出码 ${res.status === null ? 'signal' : res.status}）`);
  }
}

const ndkHome = detectNdkHome();
if (!ndkHome || !fs.existsSync(path.join(ndkHome, 'native', 'llvm'))) {
  fail(
    '未找到鸿蒙 native 工具链。请在 DevEco Studio 中安装 Native SDK，' +
    '或设置 OHOS_NDK_HOME 指向 <sdk>/default/openharmony。'
  );
}
const env = { ...process.env, OHOS_NDK_HOME: ndkHome };
console.log(`OHOS_NDK_HOME=${ndkHome}`);

// ---- 1. 构建两个 ABI（先全部产出，再统一安装，避免只更新一半） ----
for (const arch of ARCHES) {
  runOrFail(
    `[1/3] ohrs build release (${arch.ohrsArch})`,
    'ohrs',
    ['build', '--release', '-a', arch.ohrsArch, '--dist', DIST],
    { cwd: NATIVE, env }
  );
}

for (const arch of ARCHES) {
  const src = path.join(DIST, arch.dir, 'libfilesearch.so');
  if (!fs.existsSync(src)) {
    fail(`ohrs 未产出 ${arch.dir} 的 libfilesearch.so（期望 ${path.relative(ROOT, src)}）`);
  }
  if (fs.statSync(src).size === 0) {
    fail(`${path.relative(ROOT, src)} 为空文件`);
  }
}
if (!fs.existsSync(path.join(DIST, 'index.d.ts'))) {
  fail('ohrs 未生成 native/dist/index.d.ts，无法核对 N-API 契约');
}

// ---- 2. 安装到 entry/libs/（缺失/拷贝失败/内容不一致均硬失败） ----
console.log('\n[2/3] 安装 .so 到 entry/libs/');
for (const arch of ARCHES) {
  const src = path.join(DIST, arch.dir, 'libfilesearch.so');
  const dstDir = path.join(LIBS, arch.dir);
  const dst = path.join(dstDir, 'libfilesearch.so');
  fs.mkdirSync(dstDir, { recursive: true });
  try {
    fs.copyFileSync(src, dst);
  } catch (err) {
    fail(`安装 ${arch.dir} 失败：${err.message}`);
  }
  if (!fs.existsSync(dst) || fs.statSync(dst).size === 0) {
    fail(`安装后 ${path.relative(ROOT, dst)} 不存在或为空`);
  }
  const srcHash = sha256(src);
  const dstHash = sha256(dst);
  if (srcHash !== dstHash) {
    fail(`安装后 ${arch.dir} 内容不一致：dist=${srcHash.slice(0, 12)} entry/libs=${dstHash.slice(0, 12)}`);
  }
  // 显式刷新 mtime：让 verify-all 的 .so 新鲜度检查以安装完成的时刻为准。
  const now = new Date();
  fs.utimesSync(dst, now, now);
  console.log(`  installed: ${path.relative(ROOT, dst)} (${fs.statSync(dst).size} bytes, sha256 ${dstHash.slice(0, 12)}…)`);
}

// ---- 3. N-API 契约检查（dist/index.d.ts ↔ entry index.d.ts ↔ Rust ↔ bridge） ----
runOrFail(
  '[3/3] N-API 契约检查（tools/contract-check.mjs）',
  process.execPath,
  [path.join(ROOT, 'tools', 'contract-check.mjs')],
  { cwd: ROOT }
);

console.log('\nnative build done.');
