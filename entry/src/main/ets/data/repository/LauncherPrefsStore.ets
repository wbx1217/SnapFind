import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN } from '../../common/constants/AppConfig';
import { decodeHotkey, encodeHotkey, HotkeySpec } from '../../domain/QuickLauncherPolicy';

const TAG: string = 'LauncherPrefsStore';
const STORE_NAME: string = 'launcher_prefs';
const KEY_CUSTOM_HOTKEY: string = 'custom_hotkey';
const KEY_CLOSE_TO_TRAY: string = 'close_to_tray';
const KEY_TRAY_HINT_SHOWN: string = 'tray_hint_shown';

export interface LauncherPrefs {
  customHotkey: HotkeySpec | null;
  closeToTray: boolean;
  trayHintShown: boolean;
}

/**
 * 全局快速启动器与系统托盘的用户偏好持久化。
 *
 * 与主列表的 PreferenceStore 独立分库，所有异常静默降级默认值，不阻断冷启动。
 */
export class LauncherPrefsStore {
  private context: common.UIAbilityContext;
  private store: preferences.Preferences | null = null;
  private saveChain: Promise<void> = Promise.resolve();

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  async initialize(): Promise<boolean> {
    try {
      this.store = await preferences.getPreferences(this.context, STORE_NAME);
      return true;
    } catch (err) {
      hilog.error(LOG_DOMAIN, TAG, 'open launcher_prefs failed: %{public}s', JSON.stringify(err));
      return false;
    }
  }

  async readAll(): Promise<LauncherPrefs> {
    if (this.store === null) {
      return { customHotkey: null, closeToTray: true, trayHintShown: false };
    }
    let customHotkey: HotkeySpec | null = null;
    let closeToTray: boolean = true;
    let trayHintShown: boolean = false;
    try {
      const rawHotkey = await this.store.get(KEY_CUSTOM_HOTKEY, '');
      if (typeof rawHotkey === 'string' && rawHotkey.length > 0) {
        customHotkey = decodeHotkey(rawHotkey);
      }
    } catch (_err) {
      customHotkey = null;
    }
    try {
      const rawTray = await this.store.get(KEY_CLOSE_TO_TRAY, true);
      closeToTray = typeof rawTray === 'boolean' ? rawTray : true;
    } catch (_err) {
      closeToTray = true;
    }
    try {
      const rawHint = await this.store.get(KEY_TRAY_HINT_SHOWN, false);
      trayHintShown = typeof rawHint === 'boolean' ? rawHint : false;
    } catch (_err) {
      trayHintShown = false;
    }
    return { customHotkey, closeToTray, trayHintShown };
  }

  saveCustomHotkey(spec: HotkeySpec | null): Promise<void> {
    if (this.store === null) {
      return Promise.resolve();
    }
    const encoded = spec ? encodeHotkey(spec) : '';
    const store = this.store;
    this.saveChain = this.saveChain.then(async () => {
      try {
        await store.put(KEY_CUSTOM_HOTKEY, encoded);
        await store.flush();
      } catch (err) {
        hilog.warn(LOG_DOMAIN, TAG, 'save custom_hotkey failed: %{public}s', JSON.stringify(err));
      }
    });
    return this.saveChain;
  }

  saveCloseToTray(enabled: boolean): Promise<void> {
    if (this.store === null) {
      return Promise.resolve();
    }
    const store = this.store;
    this.saveChain = this.saveChain.then(async () => {
      try {
        await store.put(KEY_CLOSE_TO_TRAY, enabled);
        await store.flush();
      } catch (err) {
        hilog.warn(LOG_DOMAIN, TAG, 'save close_to_tray failed: %{public}s', JSON.stringify(err));
      }
    });
    return this.saveChain;
  }

  saveTrayHintShown(shown: boolean): Promise<void> {
    if (this.store === null) {
      return Promise.resolve();
    }
    const store = this.store;
    this.saveChain = this.saveChain.then(async () => {
      try {
        await store.put(KEY_TRAY_HINT_SHOWN, shown);
        await store.flush();
      } catch (err) {
        hilog.warn(LOG_DOMAIN, TAG, 'save tray_hint_shown failed: %{public}s', JSON.stringify(err));
      }
    });
    return this.saveChain;
  }
}
