#!/usr/bin/env node
/**
 * SnapFind HarmonyOS 2in1 Emulator Control Harness (zero external deps).
 * Wraps `hdc` + `uitest` + `aa` + `hilog` so agents drive the real app by stable
 * ArkUI `id`, `accessibilityText`, or visible `text` handles instead of guessing pixels.
 */
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, '../../../..');
const BUNDLE = 'com.pangyou.snapfind';
const ABILITY = 'EntryAbility';
const DOCS_BASE = '/storage/media/100/local/files/Docs';
const DEFAULT_HAP = path.join(REPO_ROOT, 'entry/build/default/outputs/default/entry-default-signed.hap');
const DEFAULT_HDC = process.env.HDC_BIN
  || (process.platform === 'win32'
    ? 'D:\\Program Files\\Huawei\\DevEco Studio\\sdk\\default\\openharmony\\toolchains\\hdc.exe'
    : 'hdc');

const KEY_CODES = {
  Enter: '2054',
  Backspace: '2055',
  Escape: '2070',
  Down: '2013',
  Up: '2012',
  Left: '2014',
  Right: '2015',
  Space: '2050',
  Home: '2081',
  End: '2082',
  Tab: '2049',
  Shift: '2047',
};

function hdc(args, allowFail = false) {
  try {
    return execFileSync(DEFAULT_HDC, args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();
  } catch (err) {
    if (allowFail) {
      return (err.stdout || '') + (err.stderr || '');
    }
    const msg = (err.stderr || err.stdout || err.message || '').toString().trim();
    console.error(`[emu-control] hdc ${args.join(' ')} failed: ${msg}`);
    process.exit(1);
  }
}

function shell(cmd, allowFail = false) {
  return hdc(['shell', cmd], allowFail);
}

function sleepMs(ms) {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
}

function parseBounds(boundsStr) {
  const m = /\[(\d+),(\d+)\]\[(\d+),(\d+)\]/.exec(boundsStr || '');
  if (!m) return null;
  const x1 = Number(m[1]);
  const y1 = Number(m[2]);
  const x2 = Number(m[3]);
  const y2 = Number(m[4]);
  return { x1, y1, x2, y2, cx: Math.round((x1 + x2) / 2), cy: Math.round((y1 + y2) / 2) };
}

function dumpLayoutJson() {
  const remote = '/data/local/tmp/snapfind_layout.json';
  const local = path.join(os.tmpdir(), `snapfind_layout_${process.pid}.json`);
  shell(`rm -f ${remote}`, true);
  shell(`uitest dumpLayout -p ${remote}`);
  hdc(['file', 'recv', remote, local]);
  const raw = fs.readFileSync(local, 'utf8');
  try { fs.unlinkSync(local); } catch (_) {}
  return JSON.parse(raw);
}

function flattenNodes(node, out = []) {
  if (!node || typeof node !== 'object') return out;
  const a = node.attributes || {};
  const bounds = parseBounds(a.bounds);
  if (bounds && (a.id || a.accessibilityText || a.text || a.hint)) {
    out.push({
      type: a.type || '',
      id: a.id || '',
      acc: a.accessibilityText || '',
      text: a.text || '',
      hint: a.hint || '',
      bounds,
    });
  }
  if (Array.isArray(node.children)) {
    for (const child of node.children) flattenNodes(child, out);
  }
  return out;
}

function findNode(nodes, selector) {
  if (selector.startsWith('id:')) {
    const target = selector.slice(3);
    return nodes.find((n) => n.id === target) || null;
  }
  if (selector.startsWith('acc:')) {
    const target = selector.slice(4);
    return nodes.find((n) => n.acc === target || n.acc.includes(target)) || null;
  }
  if (selector.startsWith('text:')) {
    const target = selector.slice(5);
    return nodes.find((n) => n.text === target || n.text.includes(target)) || null;
  }
  return nodes.find((n) => n.id === selector || n.acc === selector || n.text.includes(selector)) || null;
}

function cmdDoctor() {
  const targets = hdc(['list', 'targets'], true);
  if (!targets || targets.includes('[Empty]')) {
    console.error('DOCTOR FAIL: no HarmonyOS emulator/device connected (`hdc list targets` empty)');
    process.exit(1);
  }
  const installed = shell(`bm dump -n ${BUNDLE} | head -n 5`, true);
  const hasApp = installed.includes(BUNDLE);
  const pid = shell(`pidof ${BUNDLE}`, true).trim();
  const desktopCount = shell(`ls -1 ${DOCS_BASE}/Desktop 2>/dev/null | wc -l`, true).trim();
  const hapExists = fs.existsSync(DEFAULT_HAP);
  let hasSearchInput = false;
  let needsAuth = false;
  if (pid) {
    try {
      const nodes = flattenNodes(dumpLayoutJson());
      hasSearchInput = Boolean(findNode(nodes, 'id:main_search_input'));
      needsAuth = Boolean(findNode(nodes, 'acc:尚未授权个人目录，点击授权'));
    } catch (_) {}
  }
  console.log(JSON.stringify({
    target: targets.split(/\r?\n/)[0].trim(),
    hapExists,
    installed: hasApp,
    runningPid: pid || null,
    desktopFileCount: Number(desktopCount) || 0,
    searchInputVisible: hasSearchInput,
    needsAuth,
  }, null, 2));
  if (!hasApp) process.exit(2);
}

function cmdInstall(hapPath) {
  const hap = hapPath ? path.resolve(hapPath) : DEFAULT_HAP;
  if (!fs.existsSync(hap)) {
    console.error(`HAP not found: ${hap}. Run tools/verify-all.sh first.`);
    process.exit(1);
  }
  console.log(hdc(['install', '-r', hap]));
}

function cmdLaunch() {
  shell(`aa force-stop ${BUNDLE}`, true);
  shell('hilog -r', true);
  console.log(shell(`aa start -a ${ABILITY} -b ${BUNDLE}`));
  for (let i = 0; i < 15; i++) {
    sleepMs(800);
    try {
      const nodes = flattenNodes(dumpLayoutJson());
      if (findNode(nodes, 'id:main_search_input') || findNode(nodes, 'acc:尚未授权个人目录，点击授权')) {
        console.log('READY: SnapFind UI rendered');
        return;
      }
    } catch (_) {}
  }
  console.error('LAUNCH TIMEOUT: SnapFind UI did not appear within 12s');
  process.exit(1);
}

function cmdStop() {
  console.log(shell(`aa force-stop ${BUNDLE}`, true) || 'stopped');
}

function cmdLayout(outPath) {
  const tree = dumpLayoutJson();
  const nodes = flattenNodes(tree);
  if (outPath) {
    fs.mkdirSync(path.dirname(path.resolve(outPath)), { recursive: true });
    fs.writeFileSync(outPath, JSON.stringify(tree, null, 2), 'utf8');
  }
  for (const n of nodes) {
    const label = [
      n.id ? `id=${n.id}` : '',
      n.acc ? `acc="${n.acc}"` : '',
      n.text ? `text="${n.text}"` : '',
      !n.text && n.hint ? `hint="${n.hint}"` : '',
    ].filter(Boolean).join(' ');
    console.log(`[${n.bounds.cx},${n.bounds.cy}] ${n.type} ${label}`);
  }
}

function cmdClick(selector) {
  const nodes = flattenNodes(dumpLayoutJson());
  const hit = findNode(nodes, selector);
  if (!hit) {
    console.error(`NOT FOUND: selector "${selector}"`);
    process.exit(1);
  }
  shell(`uitest uiInput click ${hit.bounds.cx} ${hit.bounds.cy}`);
  console.log(`CLICKED ${selector} at (${hit.bounds.cx}, ${hit.bounds.cy})`);
}

function probeImeLang() {
  let nodes = flattenNodes(dumpLayoutJson());
  const box = findNode(nodes, 'id:main_search_input');
  if (!box) return null;
  const before = box.text || '';
  shell(`uitest uiInput inputText ${box.bounds.cx} ${box.bounds.cy} ':'`);
  sleepMs(200);
  nodes = flattenNodes(dumpLayoutJson());
  const afterBox = findNode(nodes, 'id:main_search_input');
  const after = (afterBox && afterBox.text) || '';
  let lang = null;
  if (after.length > before.length) {
    const ch = after.slice(-1);
    if (ch === ':') lang = 'en';
    else if (ch === '：') lang = 'zh';
    shell(`uitest uiInput keyEvent ${KEY_CODES.Backspace}`);
    sleepMs(150);
  }
  return lang;
}

function cmdIme(target) {
  if (target !== 'en' && target !== 'zh') {
    console.error('Usage: emu-control.mjs ime <en|zh>');
    process.exit(2);
  }
  let cur = probeImeLang();
  if (cur === target) {
    console.log(`IME already ${target}`);
    return;
  }
  for (let attempt = 0; attempt < 2; attempt++) {
    shell(`uitest uiInput keyEvent ${KEY_CODES.Shift}`);
    sleepMs(350);
    cur = probeImeLang();
    if (cur === target) {
      console.log(`IME switched to ${target}`);
      return;
    }
  }
  console.error(`IME switch failed: expected ${target}, observed ${cur || 'unknown'}`);
  process.exit(1);
}

function cmdType(selector, text) {
  const nodes = flattenNodes(dumpLayoutJson());
  const hit = findNode(nodes, selector);
  if (!hit) {
    console.error(`NOT FOUND: selector "${selector}"`);
    process.exit(1);
  }
  // uitest uiInput inputText trims trailing whitespace; send explicit Space keyEvent when needed.
  const trailingSpaces = text.length - text.trimEnd().length;
  const body = text.trimEnd();
  if (body.length > 0) {
    const safe = body.replace(/'/g, `'\\''`);
    shell(`uitest uiInput inputText ${hit.bounds.cx} ${hit.bounds.cy} '${safe}'`);
  } else {
    shell(`uitest uiInput click ${hit.bounds.cx} ${hit.bounds.cy}`);
  }
  for (let i = 0; i < trailingSpaces; i++) {
    sleepMs(100);
    shell(`uitest uiInput keyEvent ${KEY_CODES.Space}`);
  }
  console.log(`TYPED "${text}" into ${selector} at (${hit.bounds.cx}, ${hit.bounds.cy})`);
}

function cmdKey(name) {
  const code = KEY_CODES[name] || name;
  shell(`uitest uiInput keyEvent ${code}`);
  console.log(`KEY ${name} (${code})`);
}

function cmdScreenshot(outPath) {
  if (!outPath) {
    console.error('Usage: emu-control.mjs screenshot <out.png>');
    process.exit(2);
  }
  const absOut = path.resolve(outPath);
  fs.mkdirSync(path.dirname(absOut), { recursive: true });
  const remote = '/data/local/tmp/snapfind_screen.png';
  shell(`rm -f ${remote}`, true);
  shell(`uitest screenCap -p ${remote}`);
  hdc(['file', 'recv', remote, absOut]);
  shell(`rm -f ${remote}`, true);
  console.log(`SCREENSHOT saved: ${absOut}`);
}

function cmdLogs(outPath) {
  const out = shell('hilog -x | grep -iE "FileSearch|SnapFind|filesearch|JsError|cppcrash" | tail -n 120', true);
  if (outPath) {
    fs.mkdirSync(path.dirname(path.resolve(outPath)), { recursive: true });
    fs.writeFileSync(outPath, out + '\n', 'utf8');
  }
  console.log(out || '(no SnapFind hilog entries)');
}

function cmdSeedFile(subpath) {
  if (!subpath || subpath.includes('..')) {
    console.error('Usage: emu-control.mjs seed-file Desktop/test_verify.txt');
    process.exit(2);
  }
  const safe = subpath.replace(/'/g, `'\\''`);
  shell(`touch '${DOCS_BASE}/${safe}'`);
  console.log(`SEEDED ${DOCS_BASE}/${subpath}`);
}

function cmdRmFile(subpath) {
  if (!subpath || subpath.includes('..')) {
    console.error('Usage: emu-control.mjs rm-file Desktop/test_verify.txt');
    process.exit(2);
  }
  const safe = subpath.replace(/'/g, `'\\''`);
  shell(`rm -f '${DOCS_BASE}/${safe}'`);
  console.log(`REMOVED ${DOCS_BASE}/${subpath}`);
}

const [, , cmd, ...rest] = process.argv;
switch (cmd) {
  case 'doctor': cmdDoctor(); break;
  case 'install': cmdInstall(rest[0]); break;
  case 'launch': cmdLaunch(); break;
  case 'stop': cmdStop(); break;
  case 'layout': cmdLayout(rest[0]); break;
  case 'click': cmdClick(rest[0]); break;
  case 'ime': cmdIme(rest[0]); break;
  case 'type': cmdType(rest[0], rest.slice(1).join(' ')); break;
  case 'key': cmdKey(rest[0]); break;
  case 'screenshot': cmdScreenshot(rest[0]); break;
  case 'logs': cmdLogs(rest[0]); break;
  case 'seed-file': cmdSeedFile(rest[0]); break;
  case 'rm-file': cmdRmFile(rest[0]); break;
  default:
    console.log('Usage: node emu-control.mjs <doctor|install|launch|stop|layout|click|ime|type|key|screenshot|logs|seed-file|rm-file> [args]');
    process.exit(cmd ? 2 : 0);
}
