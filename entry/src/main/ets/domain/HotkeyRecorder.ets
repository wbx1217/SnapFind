import {
  HotkeySpec,
  KEY_ALT_LEFT,
  KEY_CTRL_LEFT,
  KEY_ESCAPE,
  KEY_SHIFT_LEFT,
  formatSingleKeyLabel,
  isMetaKey,
  normalizeModifierKey,
  validateHotkeySpec
} from './QuickLauncherPolicy';

export const RECORDER_HINT: string = '请按下组合键（如 Alt + Q）';

/** 一次按键输入：ctrl/alt/shift 来自事件的修饰键状态，用于弥补漏收的修饰键按下事件。 */
export interface RecorderKeyInput {
  readonly keyCode: number;
  readonly isDown: boolean;
  readonly ctrl: boolean;
  readonly alt: boolean;
  readonly shift: boolean;
}

export type RecorderOutcomeKind = 'ignored' | 'preview' | 'captured' | 'rejected' | 'cancelled';

export interface RecorderOutcome {
  readonly kind: RecorderOutcomeKind;
  /** preview 时的实时预览文案。 */
  readonly label: string;
  /** captured 时的合法热键。 */
  readonly spec: HotkeySpec | null;
  /** rejected 时的原因。 */
  readonly reason: string;
}

function outcome(kind: RecorderOutcomeKind, label: string, spec: HotkeySpec | null, reason: string): RecorderOutcome {
  return { kind, label, spec, reason };
}

/**
 * 热键录制状态机（纯逻辑）。
 *
 * 为什么独立出来：真机/模拟器的按键事件差异大（修饰键 Down/Up 可能漏收），
 * 把「怎么从事件流得到热键」做成可单测的纯函数，UI 只负责喂事件和展示结果。
 * 双保险：既跟踪修饰键按下/抬起，也读取每个事件自带的修饰键状态。
 */
export class HotkeyRecorder {
  private held: Set<number> = new Set<number>();

  reset(): void {
    this.held.clear();
  }

  private currentMods(input: RecorderKeyInput, releasedMod: number | null): number[] {
    const mods = new Set<number>();
    this.held.forEach((m: number) => mods.add(m));
    if (input.ctrl) {
      mods.add(KEY_CTRL_LEFT);
    }
    if (input.alt) {
      mods.add(KEY_ALT_LEFT);
    }
    if (input.shift) {
      mods.add(KEY_SHIFT_LEFT);
    }
    if (releasedMod !== null) {
      mods.delete(releasedMod);
    }
    const ordered: number[] = [];
    const order: number[] = [KEY_CTRL_LEFT, KEY_ALT_LEFT, KEY_SHIFT_LEFT];
    for (let i = 0; i < order.length; i++) {
      if (mods.has(order[i])) {
        ordered.push(order[i]);
      }
    }
    return ordered;
  }

  private previewLabel(mods: number[]): string {
    if (mods.length === 0) {
      return RECORDER_HINT;
    }
    const parts: string[] = [];
    for (let i = 0; i < mods.length; i++) {
      parts.push(formatSingleKeyLabel(mods[i]));
    }
    return `${parts.join(' + ')} + …`;
  }

  feed(input: RecorderKeyInput): RecorderOutcome {
    const mod = normalizeModifierKey(input.keyCode);
    if (mod !== null) {
      let released: number | null = null;
      if (input.isDown) {
        this.held.add(mod);
      } else {
        this.held.delete(mod);
        released = mod;
      }
      return outcome('preview', this.previewLabel(this.currentMods(input, released)), null, '');
    }

    if (!input.isDown || isMetaKey(input.keyCode)) {
      return outcome('ignored', '', null, '');
    }

    const mods = this.currentMods(input, null);
    if (input.keyCode === KEY_ESCAPE) {
      if (mods.length === 0) {
        this.held.clear();
        return outcome('cancelled', '', null, '');
      }
      return outcome('rejected', '', null, 'Esc 不能作为热键主键');
    }

    const result = validateHotkeySpec(mods, input.keyCode);
    if (!result.ok || !result.spec) {
      return outcome('rejected', '', null, result.reason ? result.reason : '不支持的组合键');
    }
    this.held.clear();
    return outcome('captured', result.spec.label, result.spec, '');
  }
}
