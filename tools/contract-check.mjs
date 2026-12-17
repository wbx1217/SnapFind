/**
 * N-API 静态契约检查（零第三方依赖，Node 24 可直接运行）。
 *
 * 真相源：`native/src/napi_api.rs` 的 `#[napi]` / `#[napi(js_name = "...")]` 自由函数与
 * `#[napi(object)]` 结构体（裸 `#[napi]` 按 napi-derive 规则映射为 camelCase JS 名）。
 * 同时核对三处消费方，任何一处漂移都硬失败（退出码 1）：
 *   1. `native/dist/index.d.ts`            —— ohrs 生成的声明（build-ohos.sh 在 ohrs build 之后检查）
 *   2. `entry/src/main/cpp/types/libfilesearch/index.d.ts` —— 手写声明（字段名/可选性/参数必须一致）
 *   3. `entry/src/main/ets/data/native/SearchEngineBridge.ets` —— 桥接层实际调用的方法名、实参顺序/值
 *
 * 覆盖范围：
 *   - 导出函数名集合（Rust / dist / entry / bridge 四处必须完全相等）
 *   - 每个函数的参数个数、参数名（camelCase）、必填/可选性、基础类型
 *   - 每个函数的返回类型（含 `Result<T>` / `AsyncTask<T>` / `Vec<T>` / `Option<T>` 递归解包；
 *     `AsyncTask<Task>` 从 `impl Task for Task` 的 `JsValue` 推 Promise 结果类型）与 d.ts 归一化比较
 *   - entry 默认导出 engine 对象的方法名/参数/返回类型必须与命名导出一致
 *   - 桥接层每个 `engine.<fn>(...)` 调用的实参个数与顺序必须逐位对应 TS 参数名（如 searchAsync 的
 *     `searchSeq`/`searchLane` 不可省略或与 `mode`/`utcOffsetSec` 互换）
 *   - 每个 `#[napi(object)]` 结构体的字段名（camelCase）、必填/可选性、基础类型
 *   - 关键字段的显式清单（CRITICAL_FIELDS）
 *   - 64 位字节数约定：`size` / `bytes` / `totalBytes` 字段在 Rust 侧必须是 `String`（禁止 u64 → BigInt）
 *
 * 用法：node tools/contract-check.mjs [--root <fixture-root>]
 * `--root` 仅供 `tools/contract-check.selftest.mjs` 的 fixture 使用（相对路径结构与仓库相同）。
 */
import fs from 'node:fs';
import path from 'node:path';

const rootArgIndex = process.argv.indexOf('--root');
if (rootArgIndex >= 0 && rootArgIndex + 1 >= process.argv.length) {
  console.error('[contract] --root 缺少目录参数');
  process.exit(2);
}
const ROOT = rootArgIndex >= 0
  ? path.resolve(process.argv[rootArgIndex + 1])
  : path.resolve(import.meta.dirname, '..');
const RUST_API = path.join(ROOT, 'native/src/napi_api.rs');
const DIST_DTS = path.join(ROOT, 'native/dist/index.d.ts');
const ENTRY_DTS = path.join(ROOT, 'entry/src/main/cpp/types/libfilesearch/index.d.ts');
const BRIDGE = path.join(ROOT, 'entry/src/main/ets/data/native/SearchEngineBridge.ets');

const errors = [];
const notes = [];

function fail(message) {
  errors.push(message);
}

function readRequired(file, label) {
  if (!fs.existsSync(file)) {
    fail(`${label} 不存在：${path.relative(ROOT, file)}`);
    return '';
  }
  return fs.readFileSync(file, 'utf8');
}

function stripComments(source) {
  return source
    .replace(/\/\*[\s\S]*?\*\//g, '')
    .replace(/(^|[^:\\])\/\/[^\n]*/g, '$1');
}

function snakeToCamel(name) {
  return name.replace(/_([a-z0-9])/g, (_all, ch) => ch.toUpperCase());
}

/** 按顶层逗号切分（忽略泛型/括号/字符串内的逗号）。 */
function splitTopLevel(text, delimiter = ',') {
  const parts = [];
  let depth = 0;
  let quote = '';
  let current = '';
  for (let i = 0; i < text.length; i++) {
    const ch = text[i];
    if (quote.length > 0) {
      current += ch;
      if (ch === quote && text[i - 1] !== '\\') {
        quote = '';
      }
      continue;
    }
    if (ch === '"' || ch === "'" || ch === '`') {
      quote = ch;
      current += ch;
      continue;
    }
    if (ch === '<' || ch === '(' || ch === '[' || ch === '{') {
      depth += 1;
    } else if (ch === '>' || ch === ')' || ch === ']' || ch === '}') {
      depth -= 1;
    }
    if (ch === delimiter && depth === 0) {
      parts.push(current);
      current = '';
      continue;
    }
    current += ch;
  }
  parts.push(current);
  return parts.map((p) => p.trim()).filter((p) => p.length > 0);
}

/** 解析 `Name<inner>`（要求 `<` 与末尾 `>` 配对且中间平衡）；不是单一外层泛型则返回 null。 */
function parseOuterGeneric(type) {
  const t = type.trim();
  const m = /^([A-Za-z_][\w:]*)\s*</.exec(t);
  if (!m || !t.endsWith('>')) {
    return null;
  }
  let depth = 0;
  for (let i = m[0].length - 1; i < t.length; i++) {
    if (t[i] === '<') {
      depth += 1;
    } else if (t[i] === '>') {
      depth -= 1;
      if (depth === 0 && i !== t.length - 1) {
        return null;
      }
    }
  }
  if (depth !== 0) {
    return null;
  }
  return {
    name: m[1].split('::').pop(),
    rawName: m[1],
    inner: t.slice(m[0].length, -1).trim(),
  };
}

/** 找到 `openIndex`（指向 `(`）对应的 `)`；忽略字符串字面量内的括号。失败返回 -1。 */
function findMatchingParen(source, openIndex) {
  let depth = 0;
  let quote = '';
  for (let i = openIndex; i < source.length; i++) {
    const ch = source[i];
    if (quote.length > 0) {
      if (ch === '\\') {
        i += 1;
        continue;
      }
      if (ch === quote) {
        quote = '';
      }
      continue;
    }
    if (ch === '"' || ch === "'" || ch === '`') {
      quote = ch;
      continue;
    }
    if (ch === '(') {
      depth += 1;
    } else if (ch === ')') {
      depth -= 1;
      if (depth === 0) {
        return i;
      }
    }
  }
  return -1;
}

function normalizeExpr(expr) {
  return expr.replace(/\s+/g, ' ').trim();
}

function lineOfIndex(source, index) {
  return source.slice(0, index).split('\n').length;
}

// ---------------------------------------------------------------------------
// 1. Rust 真相源
// ---------------------------------------------------------------------------
const rustRaw = readRequired(RUST_API, 'Rust N-API 源文件');
const rust = stripComments(rustRaw);

const rustStructs = new Map();
{
  const re = /#\[napi\(object\)\]\s*pub\s+struct\s+(\w+)\s*\{([\s\S]*?)\n\}/g;
  let match;
  while ((match = re.exec(rust)) !== null) {
    const name = match[1];
    const body = match[2];
    const fields = [];
    const fieldRe = /pub\s+(\w+)\s*:\s*([^,]+),/g;
    let fm;
    while ((fm = fieldRe.exec(body)) !== null) {
      fields.push({ name: snakeToCamel(fm[1]), rustName: fm[1], rustType: fm[2].trim() });
    }
    if (fields.length === 0) {
      fail(`Rust 结构体 ${name} 未解析到任何字段（解析器或源码格式异常）`);
    }
    rustStructs.set(name, fields);
  }
  if (rustStructs.size === 0) {
    fail('未能从 native/src/napi_api.rs 解析到任何 #[napi(object)] 结构体');
  }
}

/**
 * `impl Task for X` 的 `JsValue`（异步 resolve 到 JS 的值）或非元组 `Output`。
 * 注意 SearchTask 的 `Output` 是 Rust 内部元组 `(QueryResult, IndexSnapshot)`，真正跨 NAPI
 * 的结果是 `type JsValue = JsSearchResult;`，因此优先取 JsValue，避免把内部 Output 当 JS 返回类型。
 */
const rustTaskJsValues = new Map();
{
  const implRe = /impl\s+Task\s+for\s+(\w+)\s*\{([\s\S]*?)\n\}/g;
  let im;
  while ((im = implRe.exec(rust)) !== null) {
    const taskName = im[1];
    const body = im[2];
    const jsValue = /\btype\s+JsValue\s*=\s*([^;]+);/.exec(body);
    const output = /\btype\s+Output\s*=\s*([^;]+);/.exec(body);
    if (jsValue) {
      rustTaskJsValues.set(taskName, jsValue[1].trim());
    } else if (output && !output[1].trim().startsWith('(')) {
      rustTaskJsValues.set(taskName, output[1].trim());
    }
  }
  if (rustTaskJsValues.size === 0) {
    fail('未能从 native/src/napi_api.rs 解析到任何 `impl Task for ...` 的 JsValue/Output');
  }
}

const rustFns = new Map();
const bareNapiFns = [];
{
  // 同时识别：
  //   - `#[napi(js_name = "...", catch_unwind)]` / `#[napi(catch_unwind, js_name = "...")]`
  //   - 裸 `#[napi]` 或 `#[napi(catch_unwind)]` 自由函数（napi-derive 默认把 Rust 名转 camelCase）
  // 跳过 `#[napi(object)] struct` 与 `#[napi] impl Task`（属性后不是 fn）。
  // 属性与 fn 之间可能夹着 `#[allow(...)]` 等其它属性，前面可能有 `pub`/`async`。
  const re = /#\[napi(?:\(([^\]]*)\))?\]\s*(?:#\[[^\]]*\]\s*)*(?:pub\s+)?(?:async\s+)?fn\s+(\w+)\s*\(([\s\S]*?)\)\s*(?:->\s*([\s\S]*?))?\s*\{/g;
  let match;
  while ((match = re.exec(rust)) !== null) {
    const attrBody = (match[1] || '').trim();
    const rustName = match[2];
    const jsNameMatch = /\bjs_name\s*=\s*"([^"]+)"/.exec(attrBody);
    const jsName = jsNameMatch ? jsNameMatch[1] : snakeToCamel(rustName);
    if (!jsNameMatch) {
      bareNapiFns.push({ rustName, jsName, attrBody });
    }
    const paramsText = match[3];
    const returnType = (match[4] || '()').trim();
    const params = [];
    for (const raw of splitTopLevel(paramsText)) {
      if (raw === '&self' || raw === '&mut self' || raw === 'self') {
        continue;
      }
      const colon = raw.indexOf(':');
      if (colon < 0) {
        fail(`Rust 函数 ${rustName} 的参数无法解析：${raw}`);
        continue;
      }
      const paramName = raw.slice(0, colon).replace(/^mut\s+/, '').trim();
      const rustType = raw.slice(colon + 1).trim();
      params.push({ name: snakeToCamel(paramName), rustName: paramName, rustType });
    }
    if (rustFns.has(jsName)) {
      fail(`Rust 中出现重复的导出名 "${jsName}"`);
    }
    rustFns.set(jsName, { rustName, params, returnType, bare: !jsNameMatch });
  }
  if (rustFns.size === 0) {
    fail('未能从 native/src/napi_api.rs 解析到任何 #[napi] / #[napi(js_name = "...")] 导出函数');
  }
}

// ---------------------------------------------------------------------------
// 2. d.ts 解析（entry 手写 / dist 生成，共用递归下降式正则）
// ---------------------------------------------------------------------------
function parseDts(source, label) {
  const clean = stripComments(source);
  const interfaces = new Map();
  const ifaceRe = /export\s+interface\s+(\w+)\s*\{([\s\S]*?)\n\}/g;
  let im;
  while ((im = ifaceRe.exec(clean)) !== null) {
    const fields = [];
    const body = im[2];
    const fieldRe = /^\s*(\w+)(\?)?\s*:\s*([^;\n]+?);?\s*$/gm;
    let fm;
    while ((fm = fieldRe.exec(body)) !== null) {
      fields.push({ name: fm[1], optional: fm[2] === '?', dtsType: fm[3].trim() });
    }
    interfaces.set(im[1], fields);
  }

  const fns = new Map();
  const fnRe = /export\s+(?:declare\s+)?function\s+(\w+)\s*\(([\s\S]*?)\)\s*:\s*([^;\n]+?);?\s*(?=\n|$)/g;
  let fm2;
  while ((fm2 = fnRe.exec(clean)) !== null) {
    const params = [];
    for (const raw of splitTopLevel(fm2[2])) {
      const pm = /^(\w+)(\?)?\s*:\s*([\s\S]+)$/.exec(raw.trim());
      if (!pm) {
        fail(`${label} 函数 ${fm2[1]} 的参数无法解析：${raw}`);
        continue;
      }
      params.push({ name: pm[1], optional: pm[2] === '?' || /\bundefined\b/.test(pm[3]), dtsType: pm[3].trim() });
    }
    fns.set(fm2[1], { params, returnType: fm2[3].trim() });
  }

  // 手写声明里的 `declare const engine: { ... }; export default engine;`
  let defaultMethods = null;
  const defaultBlock = /declare\s+const\s+engine\s*:\s*\{([\s\S]*?)\n\}\s*;?/.exec(clean);
  if (defaultBlock) {
    defaultMethods = new Map();
    // block 捕获不含 `}` 前的换行，因此最后一个方法后面是块尾（$），不是 `\n`。
    const methodRe = /(\w+)\s*\(([\s\S]*?)\)\s*:\s*([^;\n]+?);?\s*(?=\n|$)/g;
    let mm;
    while ((mm = methodRe.exec(defaultBlock[1])) !== null) {
      defaultMethods.set(mm[1], { paramsText: mm[2], returnType: mm[3].trim() });
    }
  }
  return { interfaces, fns, defaultMethods, hasDefaultExport: /export\s+default\s+engine\b/.test(clean) };
}

const entrySource = readRequired(ENTRY_DTS, '手写 index.d.ts');
const entry = parseDts(entrySource, 'entry index.d.ts');
// native/dist 是 ohrs 的构建产物（.gitignore 忽略），全新工作区可能还没有；
// 没有时只比对 Rust ↔ entry d.ts ↔ bridge；存在时（包括 native-build 之后）必须完全一致，
// 过期即硬失败，迫使先 `--native` 重编。
const distAvailable = fs.existsSync(DIST_DTS);
const dist = distAvailable ? parseDts(fs.readFileSync(DIST_DTS, 'utf8'), 'native/dist/index.d.ts') : null;
if (!distAvailable) {
  notes.push('native/dist/index.d.ts 不存在（尚未构建/生成）：跳过与生成声明的比对；运行 --native 重编后会强制比对');
}

if (!entry.hasDefaultExport) {
  fail('entry index.d.ts 缺少 `export default engine`');
}
if (entry.defaultMethods === null) {
  fail('entry index.d.ts 缺少 `declare const engine: { ... }` 默认导出对象');
}

// ---------------------------------------------------------------------------
// 3. 类型归一化
// ---------------------------------------------------------------------------
const NUMBER_TYPES = new Set(['u8', 'u16', 'u32', 'usize', 'i8', 'i16', 'i32', 'i64', 'isize', 'f32', 'f64']);

/** Rust 类型 → 归一化 kind。 */
function rustKind(type) {
  let t = type.trim();
  let optional = false;
  if (t.startsWith('Option<') && t.endsWith('>')) {
    optional = true;
    t = t.slice('Option<'.length, -1).trim();
  }
  let kind;
  if (t === 'String') {
    kind = 'string';
  } else if (t === 'bool') {
    kind = 'boolean';
  } else if (t === 'u64') {
    // napi-ohos 会把 u64 映射成 BigInt，而本工程约定 64 位字节数走十进制 String。
    kind = 'bigint(u64)';
  } else if (NUMBER_TYPES.has(t)) {
    kind = 'number';
  } else if (t.startsWith('Vec<') && t.endsWith('>')) {
    kind = `array<${rustKind(t.slice(4, -1)).kind}>`;
  } else if (/^Js\w+$/.test(t)) {
    kind = `object:${t}`;
  } else {
    kind = `rust:${t}`;
  }
  return { optional, kind };
}

/** d.ts 类型 → 归一化 kind（entry 中省略 Js 前缀的类型自动补回，与 dist 对齐比较）。 */
function dtsKind(type, isEntry) {
  let t = type.replace(/\s+/g, '');
  let optional = false;
  const union = splitTopLevel(t, '|');
  if (union.length > 1) {
    const rest = union.filter((part) => part !== 'undefined' && part !== 'null');
    if (rest.length !== union.length) {
      optional = true;
    }
    if (rest.length !== 1) {
      return { optional, kind: `union:${t}` };
    }
    t = rest[0];
  }
  let kind;
  if (t === 'string' || t === 'number' || t === 'boolean' || t === 'void') {
    kind = t;
  } else if (/^Promise<(.+)>$/.test(t)) {
    const inner = /^Promise<(.+)>$/.exec(t)[1];
    kind = `promise<${dtsKind(inner, isEntry).kind}>`;
  } else if (/^Array<(.+)>$/.test(t)) {
    const inner = /^Array<(.+)>$/.exec(t)[1];
    kind = `array<${dtsKind(inner, isEntry).kind}>`;
  } else if (/^(.+)\[\]$/.test(t)) {
    const inner = /^(.+)\[\]$/.exec(t)[1];
    kind = `array<${dtsKind(inner, isEntry).kind}>`;
  } else if (/^Js\w+$/.test(t)) {
    kind = `object:${t}`;
  } else if (/^[A-Z]\w+$/.test(t)) {
    // entry 手写声明使用短名：SearchHit / SearchResult / TreemapTile / EngineStatus ...
    kind = isEntry ? `object:Js${t}` : `object:${t}`;
  } else {
    kind = t;
  }
  return { optional, kind };
}

function describeParams(params, isEntry, dts = false) {
  return params.map((p) => {
    if (dts) {
      const k = dtsKind(p.dtsType, isEntry);
      return { name: p.name, optional: p.optional || k.optional, kind: k.kind };
    }
    const k = rustKind(p.rustType);
    return { name: p.name, optional: k.optional, kind: k.kind };
  });
}

function compareParams(label, rustParams, dtsParams, isEntry) {
  const left = describeParams(rustParams, false);
  const right = describeParams(dtsParams, isEntry, true);
  if (left.length !== right.length) {
    fail(`${label} 参数个数不一致：Rust ${left.length} 个，d.ts ${right.length} 个（Rust: ${left.map((p) => p.name).join(',')}；d.ts: ${right.map((p) => p.name).join(',')}）`);
    return;
  }
  for (let i = 0; i < left.length; i++) {
    const a = left[i];
    const b = right[i];
    if (a.name !== b.name) {
      fail(`${label} 第 ${i + 1} 个参数名不一致：Rust ${a.name}，d.ts ${b.name}`);
    }
    if (a.optional !== b.optional) {
      fail(`${label} 参数 ${a.name} 可选性不一致：Rust ${a.optional ? '可选' : '必填'}，d.ts ${b.optional ? '可选' : '必填'}`);
    }
    if (a.kind !== b.kind) {
      fail(`${label} 参数 ${a.name} 类型不一致：Rust ${a.kind}，d.ts ${b.kind}`);
    }
  }
}

/** Rust 返回类型（已剥离外层 Result）→ 归一化 kind；支持 Vec/Option/AsyncTask 递归。 */
function rustPlainReturnKind(type, context) {
  const t = type.trim();
  if (t === '()' || t === '') {
    return 'void';
  }
  const generic = parseOuterGeneric(t);
  if (generic !== null) {
    if (generic.name === 'Result') {
      return rustPlainReturnKind(generic.inner, context);
    }
    if (generic.name === 'Option') {
      return `optional<${rustPlainReturnKind(generic.inner, context)}>`;
    }
    if (generic.name === 'Vec') {
      return `array<${rustPlainReturnKind(generic.inner, context)}>`;
    }
    if (generic.name === 'AsyncTask') {
      const taskType = generic.inner;
      const taskKey = taskType.split('::').pop();
      let jsValue = rustTaskJsValues.get(taskKey);
      if (jsValue === undefined) {
        // AsyncTask 也可能直接以 JS 值类型为泛型参数（非 impl Task 结构体）。
        if (/^Js\w+$/.test(taskKey) || taskKey === 'bool' || taskKey === 'String' || NUMBER_TYPES.has(taskKey)) {
          jsValue = taskType;
        } else {
          fail(`${context}：返回 AsyncTask<${taskType}>，但未找到 impl Task for ${taskKey} 的 JsValue/Output，无法核对 Promise 结果类型`);
          return `unresolved:AsyncTask<${taskType}>`;
        }
      }
      return `promise<${rustPlainReturnKind(jsValue, context)}>`;
    }
    fail(`${context}：不支持的 Rust 返回泛型 ${t}`);
    return `unsupported:${t}`;
  }
  if (t === 'String') {
    return 'string';
  }
  if (t === 'bool') {
    return 'boolean';
  }
  if (t === 'u64') {
    return 'bigint(u64)';
  }
  if (NUMBER_TYPES.has(t)) {
    return 'number';
  }
  if (/^Js\w+$/.test(t)) {
    return `object:${t}`;
  }
  fail(`${context}：无法归一化 Rust 返回类型 ${t}`);
  return `rust:${t}`;
}

/**
 * Rust 函数返回类型 → 期望的 d.ts 归一化 kind。
 * `Result<T>` 剥壳；`AsyncTask<Task>` 查 `impl Task::JsValue` 并归为 `promise<...>`；
 * `Vec<T>` 归为 `array<...>`；`()` → `void`。任何未知形态都显式报错，不静默跳过。
 */
function rustReturnKind(fnName, rawType) {
  const context = `导出函数 ${fnName}`;
  let t = (rawType || '').trim();
  if (t === '' || t === '()') {
    return 'void';
  }
  const outer = parseOuterGeneric(t);
  if (outer !== null && outer.name === 'Result') {
    t = outer.inner.trim();
    if (t === '()') {
      return 'void';
    }
  }
  return rustPlainReturnKind(t, context);
}

/** 比较 d.ts 返回类型与 Rust 推导 kind；返回实际 kind 供 entry/dist 交叉比较。 */
function compareReturnType(label, rustType, expectedKind, dtsReturnType, isEntry) {
  const got = dtsKind(dtsReturnType, isEntry).kind;
  if (got !== expectedKind) {
    fail(`${label} 返回类型不一致：Rust ${rustType} → ${expectedKind}，d.ts ${dtsReturnType} → ${got}`);
  }
  return got;
}

// ---------------------------------------------------------------------------
// 4. 导出函数：四处集合必须完全一致
// ---------------------------------------------------------------------------
const rustExportNames = [...rustFns.keys()].sort();
const entryExportNames = [...entry.fns.keys()].sort();

function compareNameSets(label, actual, expected) {
  const missing = expected.filter((name) => !actual.includes(name));
  const extra = actual.filter((name) => !expected.includes(name));
  if (missing.length > 0) {
    fail(`${label} 缺少导出：${missing.join(', ')}`);
  }
  if (extra.length > 0) {
    fail(`${label} 多出 Rust 未导出的函数：${extra.join(', ')}`);
  }
}

if (dist !== null) {
  compareNameSets('native/dist/index.d.ts', [...dist.fns.keys()].sort(), rustExportNames);
}
compareNameSets('entry index.d.ts', entryExportNames, rustExportNames);
if (entry.defaultMethods !== null) {
  compareNameSets('entry 默认导出 engine 对象', [...entry.defaultMethods.keys()].sort(), rustExportNames);
}

const bridgeSource = readRequired(BRIDGE, 'SearchEngineBridge.ets');
const bridgeClean = stripComments(bridgeSource);
const bridgeCalls = new Set();
{
  const re = /\bengine\.(\w+)\s*\(/g;
  let match;
  while ((match = re.exec(bridgeClean)) !== null) {
    const fnName = match[1];
    const open = match.index + match[0].length - 1;
    const close = findMatchingParen(bridgeClean, open);
    bridgeCalls.add(fnName);
    if (close < 0) {
      fail(`SearchEngineBridge.ets 中 engine.${fnName} 调用的括号不匹配，无法核对实参`);
      continue;
    }
    const args = splitTopLevel(bridgeClean.slice(open + 1, close)).map(normalizeExpr);
    const rfn = rustFns.get(fnName);
    if (rfn === undefined) {
      continue; // 未导出的方法名由下面的名字集合比较报错
    }
    const expected = rfn.params.map((p) => p.name);
    const line = lineOfIndex(bridgeClean, match.index);
    if (args.length !== expected.length) {
      fail(`SearchEngineBridge.ets:${line} engine.${fnName} 调用参数个数不一致：实际 ${args.length} 个（${args.join(', ')}），Rust/TS 签名 ${expected.length} 个（必须逐位按参数名传参：${expected.join(', ')}）`);
      continue;
    }
    for (let i = 0; i < expected.length; i++) {
      if (args[i] !== expected[i]) {
        fail(`SearchEngineBridge.ets:${line} engine.${fnName} 第 ${i + 1} 个实参不匹配 TS 参数名：应为 ${expected[i]}，实际为 ${args[i]}（必须保持顺序：${expected.join(', ')}）`);
      }
    }
  }
}
const bridgeCallNames = [...bridgeCalls].sort();
compareNameSets('SearchEngineBridge.ets 的 engine.<fn> 调用', bridgeCallNames, rustExportNames);

// 桥接层从 libfilesearch.so 导入的类型名必须都能在 entry d.ts 里找到，默认导入的 engine 必须存在。
{
  const importMatch = /import\s+(?:(\w+)\s*,\s*)?\{([^}]*)\}\s*from\s*['"]libfilesearch\.so['"]/.exec(
    stripComments(bridgeSource)
  );
  if (!importMatch) {
    fail("SearchEngineBridge.ets 未找到 `import engine, { ... } from 'libfilesearch.so'` 形式的导入");
  } else {
    if (!importMatch[1]) {
      fail('SearchEngineBridge.ets 缺少默认导入 `engine`');
    }
    const importedTypes = importMatch[2]
      .split(',')
      .map((item) => item.trim().split(/\s+as\s+/)[0].trim())
      .filter((item) => item.length > 0);
    for (const typeName of importedTypes) {
      if (!entry.interfaces.has(typeName)) {
        fail(`SearchEngineBridge.ets 导入了 entry index.d.ts 中不存在的类型 ${typeName}`);
      }
    }
    if (importedTypes.length === 0) {
      fail('SearchEngineBridge.ets 未导入任何 d.ts 类型');
    }
  }
}

// 每个函数逐一对比参数与返回类型（所有 Rust 返回形态都必须参与，不允许 AsyncTask/Result 绕过）
for (const name of rustExportNames) {
  const rfn = rustFns.get(name);
  const label = `导出函数 ${name}`;
  const expectedRet = rustReturnKind(name, rfn.returnType);
  let distRetKind = null;
  let entryRetKind = null;

  if (dist !== null && dist.fns.has(name)) {
    compareParams(`${label}（dist）`, rfn.params, dist.fns.get(name).params, false);
    distRetKind = compareReturnType(
      `${label}（dist）`,
      rfn.returnType,
      expectedRet,
      dist.fns.get(name).returnType,
      false,
    );
  }
  if (entry.fns.has(name)) {
    compareParams(`${label}（entry）`, rfn.params, entry.fns.get(name).params, true);
    entryRetKind = compareReturnType(
      `${label}（entry）`,
      rfn.returnType,
      expectedRet,
      entry.fns.get(name).returnType,
      true,
    );
    if (distRetKind !== null && entryRetKind !== distRetKind) {
      fail(`${label} 返回类型在 entry 与 dist 之间不一致：entry ${entry.fns.get(name).returnType} → ${entryRetKind}，dist ${dist.fns.get(name).returnType} → ${distRetKind}`);
    }
  }
  // default export 对象里的方法签名必须与命名导出及 Rust 完全一致（含返回类型）
  if (entry.defaultMethods !== null) {
    const dm = entry.defaultMethods.get(name);
    if (!dm) {
      fail(`entry index.d.ts 的默认导出 engine 对象缺少方法 ${name}`);
    } else {
      const params = [];
      for (const raw of splitTopLevel(dm.paramsText)) {
        const pm = /^(\w+)(\?)?\s*:\s*([\s\S]+)$/.exec(raw.trim());
        if (!pm) {
          fail(`entry 默认导出方法 ${name} 的参数无法解析：${raw}`);
          continue;
        }
        params.push({ name: pm[1], optional: pm[2] === '?' || /\bundefined\b/.test(pm[3]), dtsType: pm[3].trim() });
      }
      compareParams(`默认导出 engine.${name}`, rfn.params, params, true);
      const dmKind = dtsKind(dm.returnType, true).kind;
      if (dmKind !== expectedRet) {
        fail(`entry 默认导出 engine.${name} 返回类型不一致：Rust ${rfn.returnType} → ${expectedRet}，d.ts ${dm.returnType} → ${dmKind}`);
      }
      if (entryRetKind !== null && dmKind !== entryRetKind) {
        fail(`entry 默认导出 engine.${name} 返回类型与命名导出 ${name} 不一致：默认 ${dm.returnType} → ${dmKind}，命名 ${entry.fns.get(name).returnType} → ${entryRetKind}`);
      }
    }
  }
}

// ---------------------------------------------------------------------------
// 5. #[napi(object)] 结构体字段
// ---------------------------------------------------------------------------
function compareInterfaceFields(label, structName, fields, iface, isEntry) {
  const expected = fields.map((f) => {
    const k = rustKind(f.rustType);
    return { name: f.name, optional: k.optional, kind: k.kind, rustType: f.rustType };
  });
  const actual = iface.map((f) => {
    const k = dtsKind(f.dtsType, isEntry);
    return { name: f.name, optional: f.optional || k.optional, kind: k.kind, dtsType: f.dtsType };
  });
  const actualByName = new Map(actual.map((f) => [f.name, f]));
  const expectedByName = new Map(expected.map((f) => [f.name, f]));
  for (const exp of expected) {
    const got = actualByName.get(exp.name);
    if (!got) {
      fail(`${label} 缺少字段 ${exp.name}（Rust ${exp.rustType}）`);
      continue;
    }
    if (exp.optional !== got.optional) {
      fail(`${label} 字段 ${exp.name} 可选性不一致：Rust ${exp.optional ? '可选' : '必填'}，d.ts ${got.optional ? '可选' : '必填'}`);
    }
    if (exp.kind !== got.kind) {
      fail(`${label} 字段 ${exp.name} 类型不一致：Rust ${exp.rustType} → ${exp.kind}，d.ts ${got.dtsType} → ${got.kind}`);
    }
    if (exp.kind === 'bigint(u64)') {
      fail(`${label} 字段 ${exp.name} 使用 u64（会映射为 BigInt），64 位字节数必须用 String`);
    }
  }
  for (const got of actual) {
    if (!expectedByName.has(got.name)) {
      fail(`${label} 多出 Rust 结构体 ${structName} 中不存在的字段 ${got.name}`);
    }
  }
}

const rustStructNames = [...rustStructs.keys()].sort();
const expectedEntryInterfaceNames = rustStructNames.map((n) => n.replace(/^Js/, '')).sort();

// entry / dist 中多出的接口同样视为漂移
{
  const entryNames = [...entry.interfaces.keys()].sort();
  const missing = expectedEntryInterfaceNames.filter((n) => !entryNames.includes(n));
  const extra = entryNames.filter((n) => !expectedEntryInterfaceNames.includes(n));
  if (missing.length > 0) {
    fail(`entry index.d.ts 缺少接口：${missing.join(', ')}`);
  }
  if (extra.length > 0) {
    fail(`entry index.d.ts 多出 Rust 未定义的对象接口：${extra.join(', ')}`);
  }
  if (dist !== null) {
    const distNames = [...dist.interfaces.keys()].sort();
    const dMissing = rustStructNames.filter((n) => !distNames.includes(n));
    const dExtra = distNames.filter((n) => !rustStructNames.includes(n));
    if (dMissing.length > 0) {
      fail(`native/dist/index.d.ts 缺少接口：${dMissing.join(', ')}`);
    }
    if (dExtra.length > 0) {
      fail(`native/dist/index.d.ts 多出 Rust 未定义的对象接口：${dExtra.join(', ')}`);
    }
  }
}

for (const structName of rustStructNames) {
  const fields = rustStructs.get(structName);
  const entryName = structName.replace(/^Js/, '');
  if (entry.interfaces.has(entryName)) {
    compareInterfaceFields(`entry ${entryName}`, structName, fields, entry.interfaces.get(entryName), true);
  }
  if (dist !== null && dist.interfaces.has(structName)) {
    compareInterfaceFields(`dist ${structName}`, structName, fields, dist.interfaces.get(structName), false);
  }
}

// ---------------------------------------------------------------------------
// 6. 关键字段显式清单（防止结构体整体被删/改名后「恰好一致」）
// ---------------------------------------------------------------------------
const CRITICAL_FIELDS = {
  JsSearchHit: ['name', 'path', 'kind', 'size', 'mtime', 'verified', 'failed', 'ranges'],
  JsSearchResult: ['hits', 'totalMatched', 'truncated', 'count', 'scanning', 'calibrating', 'seq', 'cancelled'],
  JsEngineStatus: ['scanning', 'calibrating', 'metaDone', 'metaTotal', 'count', 'revision', 'roots', 'error', 'failedCount'],
  JsFileMeta: ['path', 'size', 'mtime', 'verified', 'failed', 'notFound'],
  JsTreemapResult: ['rootPath', 'rootName', 'totalBytes', 'totalFiles', 'calibrating', 'tiles', 'kindStats', 'topChildren'],
};

for (const [structName, fields] of Object.entries(CRITICAL_FIELDS)) {
  const got = new Set((rustStructs.get(structName) || []).map((f) => f.name));
  if (got.size === 0) {
    fail(`关键结构体 ${structName} 缺失（CRITICAL_FIELDS 检查）`);
    continue;
  }
  for (const field of fields) {
    if (!got.has(field)) {
      fail(`关键结构体 ${structName} 缺少关键字段 ${field}`);
    }
  }
}

// 字节数字段必须始终以十进制 String 跨 NAPI（AGENTS.md 硬不变量）
for (const structName of rustStructNames) {
  for (const field of rustStructs.get(structName)) {
    if (['size', 'bytes', 'totalBytes'].includes(field.name) && field.rustType.trim() !== 'String') {
      fail(`${structName}.${field.name} 必须是 String（十进制字节数），当前为 ${field.rustType}`);
    }
  }
}

// ---------------------------------------------------------------------------
// 7. 结果
// ---------------------------------------------------------------------------
if (errors.length > 0) {
  console.error(`[contract] N-API 契约检查失败 ${errors.length} 项：`);
  for (const item of errors) {
    console.error(`         - ${item}`);
  }
  process.exit(1);
}

console.log(
  `[contract] OK：${rustExportNames.length} 个导出函数、${rustStructNames.length} 个对象结构体；` +
  (distAvailable
    ? 'Rust ↔ entry index.d.ts ↔ native/dist/index.d.ts ↔ SearchEngineBridge 四处一致'
    : 'Rust ↔ entry index.d.ts ↔ SearchEngineBridge 一致（dist 未生成，已跳过）')
);
for (const note of notes) {
  console.log(`         ${note}`);
}
