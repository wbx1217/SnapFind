import {
  DEFAULT_HOTKEY_CANDIDATES,
  HOTKEY_PRESETS,
  HOTKEY_UNBOUND_LABEL,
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
  isBoundHotkeyLabel,
  isPresetHotkey,
  selectAvailableHotkey,
  validateHotkeySpec
} from '../.build/domain/QuickLauncherPolicy.ts';
import { describe, it, expect } from '../harness.ts';

describe('QuickLauncherPolicy / 全局热键策略与冲突回退', () => {
  it('默认候选优先 Alt+Q，被系统占用时依次降级 Alt+Space -> Ctrl+Alt+Q', () => {
    const first = selectAvailableHotkey(DEFAULT_HOTKEY_CANDIDATES, []);
    expect(first !== null && first.label === 'Alt + Q').assertTrue();

    const second = selectAvailableHotkey(DEFAULT_HOTKEY_CANDIDATES, [
      { preKeys: [KEY_ALT_RIGHT], finalKey: KEY_Q }
    ]);
    expect(second !== null && second.label === 'Alt + Space').assertTrue();

    const third = selectAvailableHotkey(DEFAULT_HOTKEY_CANDIDATES, [
      { preKeys: [KEY_ALT_LEFT], finalKey: KEY_Q },
      { preKeys: [KEY_ALT_LEFT], finalKey: KEY_SPACE }
    ]);
    expect(third !== null && third.label === 'Ctrl + Alt + Q').assertTrue();

    const none = selectAvailableHotkey(DEFAULT_HOTKEY_CANDIDATES, [
      { preKeys: [KEY_ALT_LEFT], finalKey: KEY_Q },
      { preKeys: [KEY_ALT_LEFT], finalKey: KEY_SPACE },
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

describe('QuickLauncherPolicy / 预设热键（预设-only 选键，不再提供录制器）', () => {
  it('预设列表固定为 5 个组合，默认候选全部是预设且首选 Alt+Q', () => {
    expect(HOTKEY_PRESETS.map((s) => s.label)).assertArray([
      'Alt + Q', 'Alt + Space', 'Ctrl + Alt + Q', 'Ctrl + Alt + Space', 'Ctrl + Shift + Space',
    ]);
    expect(DEFAULT_HOTKEY_CANDIDATES[0].label).assertEqual('Alt + Q');
    expect(DEFAULT_HOTKEY_CANDIDATES[0].preKeys.join(',')).assertEqual(HOTKEY_PRESETS[0].preKeys.join(','));
    expect(DEFAULT_HOTKEY_CANDIDATES[0].finalKey).assertEqual(HOTKEY_PRESETS[0].finalKey);
    for (const candidate of DEFAULT_HOTKEY_CANDIDATES) {
      expect(isPresetHotkey(candidate)).assertTrue();
    }
    for (const preset of HOTKEY_PRESETS) {
      expect(validateHotkeySpec(preset.preKeys, preset.finalKey).ok).assertTrue();
    }
  });

  it('isPresetHotkey 忽略修饰键左右差异，也接受旧版自定义热键但识别其不在预设内', () => {
    expect(isPresetHotkey({ preKeys: [KEY_ALT_RIGHT], finalKey: KEY_Q })).assertTrue();
    expect(isPresetHotkey({ preKeys: [KEY_CTRL_LEFT, KEY_ALT_LEFT], finalKey: KEY_SPACE })).assertTrue();
    expect(isPresetHotkey({ preKeys: [KEY_CTRL_LEFT, KEY_SHIFT_LEFT], finalKey: KEY_SPACE })).assertTrue();
    // 旧版自定义热键仍被 validate/编解码接受，只是不属于预设（设置页据此回退展示预设按钮）
    const legacy = { preKeys: [KEY_CTRL_LEFT, KEY_SHIFT_LEFT], finalKey: KEY_Q };
    expect(isPresetHotkey(legacy)).assertFalse();
    expect(validateHotkeySpec(legacy.preKeys, legacy.finalKey).ok).assertTrue();
  });

  it('热键未绑定文案统一为「未绑定」，旧文案「未启用」不被当作已绑定', () => {
    expect(HOTKEY_UNBOUND_LABEL).assertEqual('未绑定');
    expect(isBoundHotkeyLabel('Alt + Q')).assertTrue();
    expect(isBoundHotkeyLabel('未绑定')).assertFalse();
    expect(isBoundHotkeyLabel(' 未绑定 ')).assertFalse();
    expect(isBoundHotkeyLabel('未启用')).assertFalse();
    expect(isBoundHotkeyLabel('')).assertFalse();
  });
});
