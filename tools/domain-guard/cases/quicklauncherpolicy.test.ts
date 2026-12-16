import {
  DEFAULT_HOTKEY_CANDIDATES,
  KEY_ALT_LEFT,
  KEY_ALT_RIGHT,
  KEY_CTRL_LEFT,
  KEY_META_LEFT,
  KEY_Q,
  KEY_SHIFT_LEFT,
  KEY_SPACE,
  decodeHotkey,
  encodeHotkey,
  hotkeysConflict,
  selectAvailableHotkey,
  validateHotkeySpec
} from '../.build/domain/QuickLauncherPolicy.ts';
import { describe, it, expect } from '../harness.ts';

describe('QuickLauncherPolicy / 全局热键策略与冲突回退', () => {
  it('默认候选优先 Alt+Space，被系统占用时依次降级 Alt+Q -> Ctrl+Alt+Q', () => {
    const first = selectAvailableHotkey(DEFAULT_HOTKEY_CANDIDATES, []);
    expect(first !== null && first.label === 'Alt + Space').assertTrue();

    const second = selectAvailableHotkey(DEFAULT_HOTKEY_CANDIDATES, [
      { preKeys: [KEY_ALT_RIGHT], finalKey: KEY_SPACE }
    ]);
    expect(second !== null && second.label === 'Alt + Q').assertTrue();

    const third = selectAvailableHotkey(DEFAULT_HOTKEY_CANDIDATES, [
      { preKeys: [KEY_ALT_LEFT], finalKey: KEY_SPACE },
      { preKeys: [KEY_ALT_LEFT], finalKey: KEY_Q }
    ]);
    expect(third !== null && third.label === 'Ctrl + Alt + Q').assertTrue();

    const none = selectAvailableHotkey(DEFAULT_HOTKEY_CANDIDATES, [
      { preKeys: [KEY_ALT_LEFT], finalKey: KEY_SPACE },
      { preKeys: [KEY_ALT_LEFT], finalKey: KEY_Q },
      { preKeys: [KEY_ALT_LEFT, KEY_CTRL_LEFT], finalKey: KEY_Q }
    ]);
    expect(none).assertEqual(null);
  });

  it('校验录制热键：拒绝无修饰键与纯修饰键/Meta键，规范化修饰键顺序', () => {
    expect(validateHotkeySpec([], KEY_Q).ok).assertEqual(false);
    expect(validateHotkeySpec([KEY_CTRL_LEFT], KEY_CTRL_LEFT).ok).assertEqual(false);
    expect(validateHotkeySpec([KEY_ALT_LEFT], KEY_META_LEFT).ok).assertEqual(false);

    const ok = validateHotkeySpec([KEY_SHIFT_LEFT, KEY_ALT_RIGHT, KEY_CTRL_LEFT], KEY_Q);
    expect(ok.ok).assertTrue();
    expect(ok.spec?.label).assertEqual('Ctrl + Alt + Shift + Q');
    expect(ok.spec?.preKeys.join(',')).assertEqual(`${KEY_CTRL_LEFT},${KEY_ALT_LEFT},${KEY_SHIFT_LEFT}`);
  });

  it('热键冲突比对忽略修饰键顺序与左右差异，且编解码往返一致', () => {
    expect(hotkeysConflict(
      { preKeys: [KEY_CTRL_LEFT, KEY_ALT_LEFT], finalKey: KEY_Q },
      { preKeys: [KEY_ALT_RIGHT, KEY_CTRL_LEFT], finalKey: KEY_Q }
    )).assertTrue();

    const spec = validateHotkeySpec([KEY_CTRL_LEFT, KEY_ALT_LEFT], KEY_SPACE).spec!;
    const roundtrip = decodeHotkey(encodeHotkey(spec));
    expect(roundtrip !== null && roundtrip.label === 'Ctrl + Alt + Space').assertTrue();
    expect(decodeHotkey('bad_data')).assertEqual(null);
  });
});
