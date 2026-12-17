import {
  HOTKEY_PRESETS,
  KEY_ALT_LEFT,
  KEY_ALT_RIGHT,
  KEY_CTRL_LEFT,
  KEY_Q,
  KEY_SHIFT_LEFT,
  KEY_SPACE,
  validateHotkeySpec
} from '../.build/domain/QuickLauncherPolicy.ts';
import { HotkeyRecorder } from '../.build/domain/HotkeyRecorder.ts';
import type { RecorderKeyInput } from '../.build/domain/HotkeyRecorder.ts';
import { describe, it, expect } from '../harness.ts';

function key(code: number, isDown: boolean, ctrl: boolean = false, alt: boolean = false, shift: boolean = false): RecorderKeyInput {
  return { keyCode: code, isDown, ctrl, alt, shift };
}

describe('HotkeyRecorder / 热键录制状态机', () => {
  it('Alt 按下实时预览，再按 Q 捕获为 Alt + Q', () => {
    const rec = new HotkeyRecorder();
    const p = rec.feed(key(KEY_ALT_LEFT, true, false, true));
    expect(p.kind).assertEqual('preview');
    expect(p.label).assertEqual('Alt + …');
    const c = rec.feed(key(KEY_Q, true, false, true));
    expect(c.kind).assertEqual('captured');
    expect(c.spec?.label).assertEqual('Alt + Q');
  });

  it('漏收修饰键按下事件时，靠事件自带的修饰键状态仍能捕获（模拟器兜底）', () => {
    const rec = new HotkeyRecorder();
    const c = rec.feed(key(KEY_SPACE, true, true, true));
    expect(c.kind).assertEqual('captured');
    expect(c.spec?.label).assertEqual('Ctrl + Alt + Space');
  });

  it('Esc 取消；无修饰键、仅 Shift+字母、修饰键+Esc 均被拒绝并给出原因', () => {
    const rec = new HotkeyRecorder();
    expect(rec.feed(key(2070, true)).kind).assertEqual('cancelled');
    expect(rec.feed(key(KEY_Q, true)).kind).assertEqual('rejected');
    const shiftQ = rec.feed(key(KEY_Q, true, false, false, true));
    expect(shiftQ.kind).assertEqual('rejected');
    expect(shiftQ.reason.length > 0).assertTrue();
    expect(rec.feed(key(2070, true, false, true)).kind).assertEqual('rejected');
  });

  it('抬起修饰键后预览回退，抬起事件不会被当成热键', () => {
    const rec = new HotkeyRecorder();
    rec.feed(key(KEY_CTRL_LEFT, true, true));
    rec.feed(key(KEY_ALT_RIGHT, true, true, true));
    const up = rec.feed(key(KEY_ALT_RIGHT, false, true, true));
    expect(up.kind).assertEqual('preview');
    expect(up.label).assertEqual('Ctrl + …');
    expect(rec.feed(key(KEY_Q, false, true)).kind).assertEqual('ignored');
  });

  it('所有「常用组合」预设都合法，且标签与规范化结果一致', () => {
    for (let i = 0; i < HOTKEY_PRESETS.length; i++) {
      const p = HOTKEY_PRESETS[i];
      const r = validateHotkeySpec(p.preKeys, p.finalKey);
      expect(r.ok).assertTrue();
      expect(r.spec?.label).assertEqual(p.label);
    }
    expect(validateHotkeySpec([KEY_SHIFT_LEFT], KEY_Q).ok).assertEqual(false);
  });
});
