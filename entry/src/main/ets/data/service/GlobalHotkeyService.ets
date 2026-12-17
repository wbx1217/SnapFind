import { BusinessError } from '@kit.BasicServicesKit';
import { inputConsumer } from '@kit.InputKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN } from '../../common/constants/AppConfig';
import {
  DEFAULT_HOTKEY_CANDIDATES,
  HOTKEY_UNBOUND_LABEL,
  HotkeySpec,
  RawHotkey,
  hotkeysConflict,
  selectAvailableHotkey
} from '../../domain/QuickLauncherPolicy';

const TAG: string = 'GlobalHotkeyService';

export interface HotkeyBindResult {
  ok: boolean;
  activeSpec: HotkeySpec | null;
  errorCode?: number;
  errorMessage?: string;
}

/**
 * 全局热键系统服务封装（`@kit.InputKit` `inputConsumer`）。
 *
 * 职责单一：查询系统热键、注册/解绑单个活跃热键、处理 4200002 / 4200003 冲突错误。
 */
export class GlobalHotkeyService {
  private activeOptions: inputConsumer.HotkeyOptions | null = null;
  private activeSpec: HotkeySpec | null = null;
  private onTrigger: (() => void) | null = null;

  private readonly listener: (options: inputConsumer.HotkeyOptions) => void =
    (_options: inputConsumer.HotkeyOptions) => {
      if (this.onTrigger) {
        this.onTrigger();
      }
    };

  getActiveSpec(): HotkeySpec | null {
    return this.activeSpec;
  }

  getActiveLabel(): string {
    return this.activeSpec ? this.activeSpec.label : HOTKEY_UNBOUND_LABEL;
  }

  async fetchSystemHotkeys(): Promise<RawHotkey[]> {
    try {
      const list = await inputConsumer.getAllSystemHotkeys();
      const out: RawHotkey[] = [];
      for (let i = 0; i < list.length; i++) {
        out.push({ preKeys: list[i].preKeys, finalKey: list[i].finalKey });
      }
      return out;
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(LOG_DOMAIN, TAG, 'getAllSystemHotkeys failed: code=%{public}d', e.code);
      return [];
    }
  }

  /**
   * 按优先级注册全局热键：
   * 若存在旧版持久化的自定义热键，优先尝试它（向后兼容）；否则按 DEFAULT_HOTKEY_CANDIDATES 顺序避开系统占用并注册。
   */
  async registerBest(customSpec: HotkeySpec | null, onTrigger: () => void): Promise<HotkeyBindResult> {
    this.onTrigger = onTrigger;
    const systemHotkeys = await this.fetchSystemHotkeys();

    const orderedCandidates: HotkeySpec[] = [];
    if (customSpec) {
      orderedCandidates.push(customSpec);
    }
    for (let i = 0; i < DEFAULT_HOTKEY_CANDIDATES.length; i++) {
      const cand = DEFAULT_HOTKEY_CANDIDATES[i];
      if (!customSpec || !hotkeysConflict(customSpec, cand)) {
        orderedCandidates.push(cand);
      }
    }

    // 先按系统热键表挑一个不冲突的优先尝试
    const preferred = selectAvailableHotkey(orderedCandidates, systemHotkeys);
    if (preferred) {
      const res = this.tryBind(preferred);
      if (res.ok) {
        return res;
      }
    }

    // 兜底逐个尝试（应对其他三方应用 4200003 占用）
    for (let i = 0; i < orderedCandidates.length; i++) {
      const cand = orderedCandidates[i];
      if (preferred && hotkeysConflict(preferred, cand)) {
        continue;
      }
      const res = this.tryBind(cand);
      if (res.ok) {
        return res;
      }
    }

    return { ok: false, activeSpec: null, errorMessage: '默认热键均被占用，请在设置中切换其他预设组合' };
  }

  /** 动态换绑热键：先检测系统占用，若新键失败则自动回滚旧热键，绝不丢失已有监听。 */
  async rebind(newSpec: HotkeySpec): Promise<HotkeyBindResult> {
    if (this.activeSpec && hotkeysConflict(this.activeSpec, newSpec)) {
      return { ok: true, activeSpec: this.activeSpec };
    }
    const systemHotkeys = await this.fetchSystemHotkeys();
    for (let i = 0; i < systemHotkeys.length; i++) {
      if (hotkeysConflict(newSpec, systemHotkeys[i])) {
        return {
          ok: false,
          activeSpec: this.activeSpec,
          errorCode: 4200002,
          errorMessage: `${newSpec.label} 已被系统占用，请更换其他组合键`
        };
      }
    }

    const prevSpec = this.activeSpec;
    this.unregister();
    const bindRes = this.tryBind(newSpec);
    if (bindRes.ok) {
      return bindRes;
    }
    // 失败时恢复旧热键
    if (prevSpec) {
      this.tryBind(prevSpec);
    }
    return {
      ok: false,
      activeSpec: this.activeSpec,
      errorCode: bindRes.errorCode,
      errorMessage: bindRes.errorMessage
    };
  }

  /**
   * 强制绑定指定热键（不做占用预检），用于「恢复默认」失败后回滚到先前可用组合。
   * 失败时 activeSpec 为 null，由调用方决定后续状态。
   */
  bindExact(spec: HotkeySpec, onTrigger: () => void): HotkeyBindResult {
    this.unregister();
    this.onTrigger = onTrigger;
    return this.tryBind(spec);
  }

  private tryBind(spec: HotkeySpec): HotkeyBindResult {
    const opts: inputConsumer.HotkeyOptions = {
      preKeys: spec.preKeys.slice(),
      finalKey: spec.finalKey,
      isRepeat: false
    };
    try {
      inputConsumer.on('hotkeyChange', opts, this.listener);
      this.activeOptions = opts;
      this.activeSpec = spec;
      hilog.info(LOG_DOMAIN, TAG, 'Global hotkey bound: %{public}s', spec.label);
      return { ok: true, activeSpec: spec };
    } catch (err) {
      const e = err as BusinessError;
      let msg = `注册失败（错误码 ${e.code}）`;
      if (e.code === 4200002) {
        msg = `${spec.label} 已被系统占用`;
      } else if (e.code === 4200003) {
        msg = `${spec.label} 已被其他应用占用`;
      }
      hilog.warn(LOG_DOMAIN, TAG, 'Bind %{public}s failed: code=%{public}d', spec.label, e.code);
      return { ok: false, activeSpec: null, errorCode: e.code, errorMessage: msg };
    }
  }

  unregister(): void {
    if (this.activeOptions) {
      try {
        inputConsumer.off('hotkeyChange', this.activeOptions, this.listener);
      } catch (_err) {
        // ignore
      }
      this.activeOptions = null;
      this.activeSpec = null;
    }
  }

  destroy(): void {
    this.unregister();
    this.onTrigger = null;
  }
}
