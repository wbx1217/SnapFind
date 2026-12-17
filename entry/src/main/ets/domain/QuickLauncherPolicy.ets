/**
 * 全局热键策略与纯逻辑校验（零鸿蒙 Kit 依赖，供 domain-guard 直接单测）。
 *
 * 键码与 `@ohos.multimodalInput.keyCode.KeyCode` 严格一致：
 * - 修饰键（HarmonyOS HotkeyOptions 仅允许 Ctrl / Alt / Shift 作为 preKeys）
 * - 主键（非修饰键且非 Meta 键）
 */

export const KEY_0: number = 2000;
export const KEY_9: number = 2009;
export const KEY_A: number = 2017;
export const KEY_Q: number = 2033;
export const KEY_Z: number = 2042;
export const KEY_ALT_LEFT: number = 2045;
export const KEY_ALT_RIGHT: number = 2046;
export const KEY_SHIFT_LEFT: number = 2047;
export const KEY_SHIFT_RIGHT: number = 2048;
export const KEY_SPACE: number = 2050;
export const KEY_ESCAPE: number = 2070;
export const KEY_CTRL_LEFT: number = 2072;
export const KEY_CTRL_RIGHT: number = 2073;
export const KEY_META_LEFT: number = 2076;
export const KEY_META_RIGHT: number = 2077;
export const KEY_F1: number = 2090;
export const KEY_F12: number = 2101;

export interface RawHotkey {
  preKeys: number[];
  finalKey: number;
}

export interface HotkeySpec extends RawHotkey {
  label: string;
}

export interface HotkeyValidationResult {
  ok: boolean;
  spec?: HotkeySpec;
  reason?: string;
}

/** 规范修饰键顺序：Ctrl -> Alt -> Shift。 */
const MODIFIER_ORDER: number[] = [KEY_CTRL_LEFT, KEY_ALT_LEFT, KEY_SHIFT_LEFT];

export function isMetaKey(code: number): boolean {
  return code === KEY_META_LEFT || code === KEY_META_RIGHT;
}

export function normalizeModifierKey(code: number): number | null {
  if (code === KEY_CTRL_LEFT || code === KEY_CTRL_RIGHT) {
    return KEY_CTRL_LEFT;
  }
  if (code === KEY_ALT_LEFT || code === KEY_ALT_RIGHT) {
    return KEY_ALT_LEFT;
  }
  if (code === KEY_SHIFT_LEFT || code === KEY_SHIFT_RIGHT) {
    return KEY_SHIFT_LEFT;
  }
  return null;
}

export function isModifierKey(code: number): boolean {
  return normalizeModifierKey(code) !== null;
}

export function formatSingleKeyLabel(code: number): string {
  if (code === KEY_CTRL_LEFT || code === KEY_CTRL_RIGHT) {
    return 'Ctrl';
  }
  if (code === KEY_ALT_LEFT || code === KEY_ALT_RIGHT) {
    return 'Alt';
  }
  if (code === KEY_SHIFT_LEFT || code === KEY_SHIFT_RIGHT) {
    return 'Shift';
  }
  if (code === KEY_SPACE) {
    return 'Space';
  }
  if (code >= KEY_A && code <= KEY_Z) {
    return String.fromCharCode(65 + (code - KEY_A));
  }
  if (code >= KEY_0 && code <= KEY_9) {
    return String.fromCharCode(48 + (code - KEY_0));
  }
  if (code >= KEY_F1 && code <= KEY_F12) {
    return `F${code - KEY_F1 + 1}`;
  }
  return `Key(${code})`;
}

function canonicalizeModifiers(rawPreKeys: number[]): number[] | null {
  const seen = new Set<number>();
  for (let i = 0; i < rawPreKeys.length; i++) {
    const normalized = normalizeModifierKey(rawPreKeys[i]);
    if (normalized === null) {
      return null;
    }
    seen.add(normalized);
  }
  const ordered: number[] = [];
  for (let i = 0; i < MODIFIER_ORDER.length; i++) {
    const mod = MODIFIER_ORDER[i];
    if (seen.has(mod)) {
      ordered.push(mod);
    }
  }
  return ordered;
}

export function formatHotkeyLabel(preKeys: number[], finalKey: number): string {
  const canonical = canonicalizeModifiers(preKeys);
  const mods = canonical ? canonical : preKeys;
  const parts: string[] = [];
  for (let i = 0; i < mods.length; i++) {
    parts.push(formatSingleKeyLabel(mods[i]));
  }
  parts.push(formatSingleKeyLabel(finalKey));
  return parts.join(' + ');
}

/** 普通输入键（字母/数字/空格）：只配 Shift 作为全局热键会劫持系统级大写输入。 */
function isTypingKey(code: number): boolean {
  return (code >= KEY_A && code <= KEY_Z) || (code >= KEY_0 && code <= KEY_9) || code === KEY_SPACE;
}

export function validateHotkeySpec(preKeys: number[], finalKey: number): HotkeyValidationResult {
  if (!Number.isInteger(finalKey) || finalKey <= 0) {
    return { ok: false, reason: '请按下有效的快捷键主键' };
  }
  if (isModifierKey(finalKey) || isMetaKey(finalKey)) {
    return { ok: false, reason: '需要包含非修饰键作为主键' };
  }
  const canonical = canonicalizeModifiers(preKeys);
  if (canonical === null) {
    return { ok: false, reason: '修饰键仅支持 Ctrl、Alt 或 Shift' };
  }
  if (canonical.length === 0) {
    return { ok: false, reason: '全局热键至少需要一个修饰键（Ctrl / Alt / Shift）' };
  }
  if (canonical.length > 4) {
    return { ok: false, reason: '最多支持 4 个修饰键' };
  }
  if (canonical.length === 1 && canonical[0] === KEY_SHIFT_LEFT && isTypingKey(finalKey)) {
    return { ok: false, reason: '仅 Shift 会与日常输入冲突，请加上 Ctrl 或 Alt' };
  }
  const spec: HotkeySpec = {
    preKeys: canonical,
    finalKey,
    label: formatHotkeyLabel(canonical, finalKey)
  };
  return { ok: true, spec };
}

export const DEFAULT_HOTKEY_CANDIDATES: HotkeySpec[] = [
  { preKeys: [KEY_ALT_LEFT], finalKey: KEY_Q, label: 'Alt + Q' },
  { preKeys: [KEY_ALT_LEFT], finalKey: KEY_SPACE, label: 'Alt + Space' },
  { preKeys: [KEY_CTRL_LEFT, KEY_ALT_LEFT], finalKey: KEY_Q, label: 'Ctrl + Alt + Q' }
];

/** 设置页「常用组合」一键切换。 */
export const HOTKEY_PRESETS: HotkeySpec[] = [
  { preKeys: [KEY_ALT_LEFT], finalKey: KEY_Q, label: 'Alt + Q' },
  { preKeys: [KEY_ALT_LEFT], finalKey: KEY_SPACE, label: 'Alt + Space' },
  { preKeys: [KEY_CTRL_LEFT, KEY_ALT_LEFT], finalKey: KEY_Q, label: 'Ctrl + Alt + Q' },
  { preKeys: [KEY_CTRL_LEFT, KEY_ALT_LEFT], finalKey: KEY_SPACE, label: 'Ctrl + Alt + Space' },
  { preKeys: [KEY_CTRL_LEFT, KEY_SHIFT_LEFT], finalKey: KEY_SPACE, label: 'Ctrl + Shift + Space' }
];

/** 热键未绑定时的统一展示文案（设置/帮助/托盘判定共用，杜绝「未启用/未绑定」混用）。 */
export const HOTKEY_UNBOUND_LABEL: string = '未绑定';

/** 热键文案是否代表一个真实已绑定的组合键。 */
export function isBoundHotkeyLabel(label: string): boolean {
  const trimmed = label.trim();
  return trimmed.length > 0 && trimmed !== HOTKEY_UNBOUND_LABEL && trimmed !== '未启用';
}

/** 判断一个热键是否属于设置页可选的预设组合（用于预设-only 界面与旧版自定义热键兼容）。 */
export function isPresetHotkey(spec: RawHotkey): boolean {
  for (let i = 0; i < HOTKEY_PRESETS.length; i++) {
    if (hotkeysConflict(HOTKEY_PRESETS[i], spec)) {
      return true;
    }
  }
  return false;
}

export function hotkeysConflict(a: RawHotkey, b: RawHotkey): boolean {
  if (a.finalKey !== b.finalKey) {
    return false;
  }
  const modsA = canonicalizeModifiers(a.preKeys);
  const modsB = canonicalizeModifiers(b.preKeys);
  if (!modsA || !modsB) {
    if (a.preKeys.length !== b.preKeys.length) {
      return false;
    }
    const sortedA = a.preKeys.slice().sort((x, y) => x - y);
    const sortedB = b.preKeys.slice().sort((x, y) => x - y);
    for (let i = 0; i < sortedA.length; i++) {
      if (sortedA[i] !== sortedB[i]) {
        return false;
      }
    }
    return true;
  }
  if (modsA.length !== modsB.length) {
    return false;
  }
  for (let i = 0; i < modsA.length; i++) {
    if (modsA[i] !== modsB[i]) {
      return false;
    }
  }
  return true;
}

export function selectAvailableHotkey(
  candidates: HotkeySpec[],
  systemHotkeys: RawHotkey[]
): HotkeySpec | null {
  for (let i = 0; i < candidates.length; i++) {
    const candidate = candidates[i];
    let blocked = false;
    for (let j = 0; j < systemHotkeys.length; j++) {
      if (hotkeysConflict(candidate, systemHotkeys[j])) {
        blocked = true;
        break;
      }
    }
    if (!blocked) {
      return candidate;
    }
  }
  return null;
}

export function encodeHotkey(spec: HotkeySpec): string {
  return `${spec.preKeys.join(',')}:${spec.finalKey}`;
}

export function decodeHotkey(raw: string): HotkeySpec | null {
  const trimmed = raw.trim();
  if (trimmed.length === 0) {
    return null;
  }
  const parts = trimmed.split(':');
  if (parts.length !== 2 || parts[0].length === 0 || parts[1].length === 0) {
    return null;
  }
  const preTokens = parts[0].split(',');
  const preKeys: number[] = [];
  for (let i = 0; i < preTokens.length; i++) {
    const n = Number(preTokens[i]);
    if (!Number.isInteger(n)) {
      return null;
    }
    preKeys.push(n);
  }
  const finalKey = Number(parts[1]);
  const res = validateHotkeySpec(preKeys, finalKey);
  return res.ok && res.spec ? res.spec : null;
}
