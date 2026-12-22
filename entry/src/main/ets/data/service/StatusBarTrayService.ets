import { common } from '@kit.AbilityKit';
import { BusinessError, emitter } from '@kit.BasicServicesKit';
import lazy { image } from '@kit.ImageKit';
import { statusBarManager } from '@kit.StatusBarExtensionKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN } from '../../common/constants/AppConfig';
import { isBoundHotkeyLabel } from '../../domain/QuickLauncherPolicy';

const TAG: string = 'StatusBarTrayService';
const MENU_QUICK_SEARCH: string = 'quick_search';
const MENU_OPEN_MAIN: string = 'open_main';
const MENU_RESCAN: string = 'rescan_index';
/** addToStatusBar 回调最长等待时间：回调挂起时既不能误判为成功，也不能让 opChain/退出清理无限等待。 */
const ADD_CALLBACK_TIMEOUT_MS: number = 2000;

export interface TrayCallbacks {
  onOpenMain: () => void;
  onQuickSearch: () => void;
  onRescan: () => void;
  /** 托盘就绪状态变化（成功注册、迟到成功、销毁/移除）时通知上层刷新 trayReady。 */
  onReadyChanged?: (ready: boolean) => void;
}

/**
 * 2in1 PC 系统状态栏（托盘）服务封装。
 *
 * - 使用 24vp（48×48px @2x）纯白/纯黑极简放大镜线框图标，自动适配浅/深壁纸；
 * - 左键点击显示主窗口；
 * - 右键菜单保持精简 3 项（快速搜索 / 打开主窗口 / 重新扫描），退出直接复用系统自带项；
 * - `init` 返回**真实**注册结果；图标解码失败、add 报错或 add 回调超时均返回 false 并记录 lastError，
 *   绝不在未注册成功时让上层误以为已收至托盘。
 */
export class StatusBarTrayService {
  private context: common.UIAbilityContext | null = null;
  private callbacks: TrayCallbacks | null = null;
  private added: boolean = false;
  private adding: boolean = false;
  /** 是否发起过 addToStatusBar（含超时未回调），用于退出时尽力清理可能的幽灵图标。 */
  private addAttempted: boolean = false;
  /** 当前成功拥有图标的尝试序号（0 = 无）；用于判断迟到回调是否还能操作图标。 */
  private activeAddSeq: number = 0;
  /** 更新尝试仍在途时收到旧尝试的迟到成功：延后到更新尝试失败/解码失败/销毁时再清理旧图标。 */
  private pendingStaleIcon: boolean = false;
  private opSeq: number = 0;
  private opChain: Promise<void> = Promise.resolve();
  private listenersBound: boolean = false;
  private lastError: string = '';

  private readonly iconClickListener: (data: emitter.EventData) => void = (_data: emitter.EventData) => {
    if (this.callbacks) {
      this.callbacks.onOpenMain();
    }
  };

  private readonly rightMenuListener: (data: emitter.EventData) => void = (data: emitter.EventData) => {
    if (!this.callbacks) {
      return;
    }
    const code: string = data.data && typeof data.data['menuCode'] === 'string'
      ? (data.data['menuCode'] as string)
      : '';
    if (code === MENU_QUICK_SEARCH) {
      this.callbacks.onQuickSearch();
    } else if (code === MENU_OPEN_MAIN) {
      this.callbacks.onOpenMain();
    } else if (code === MENU_RESCAN) {
      this.callbacks.onRescan();
    }
  };

  /** 串行执行托盘操作，避免并发 add/remove 造成幽灵图标；单个操作失败不阻断后续操作。 */
  private enqueue<T>(task: () => Promise<T>): Promise<T> {
    const run = this.opChain.then(task, task);
    this.opChain = run.then((): void => {}, (): void => {});
    return run;
  }

  private buildMenuGroups(hotkeyLabel: string): statusBarManager.StatusBarGroupMenu[] {
    const quickTitle = isBoundHotkeyLabel(hotkeyLabel)
      ? `快速搜索  ${hotkeyLabel}`
      : '快速搜索';
    return [
      [
        {
          title: quickTitle,
          menuAction: {
            abilityName: 'QuickSearchAbility',
            notifyOnly: true,
            menuCode: MENU_QUICK_SEARCH
          }
        },
        {
          title: '打开主窗口',
          menuAction: {
            abilityName: 'EntryAbility',
            notifyOnly: true,
            menuCode: MENU_OPEN_MAIN
          }
        },
        {
          title: '重新扫描',
          menuAction: {
            abilityName: 'EntryAbility',
            notifyOnly: true,
            menuCode: MENU_RESCAN
          }
        }
      ]
    ];
  }

  private async decodeIcon(context: common.UIAbilityContext, resId: number): Promise<image.PixelMap | null> {
    try {
      const bytes: Uint8Array = await context.resourceManager.getMediaContent(resId);
      const imageSource = image.createImageSource(bytes.buffer.slice(0));
      const decodeOpts: image.DecodingOptions = {
        desiredSize: { width: 48, height: 48 },
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888
      };
      const pixelMap = await imageSource.createPixelMap(decodeOpts);
      await imageSource.release();
      return pixelMap;
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, TAG, 'decodeIcon failed: code=%{public}d', e.code);
      return null;
    }
  }

  /** 托盘当前是否真实注册就绪。 */
  isReady(): boolean {
    return this.added;
  }

  /** 最近一次托盘注册失败的原因（成功或销毁后清空）。 */
  getLastError(): string {
    return this.lastError;
  }

  private notifyReadyChanged(ready: boolean): void {
    const cb = this.callbacks;
    if (cb && cb.onReadyChanged) {
      try {
        cb.onReadyChanged(ready);
      } catch (err) {
        const e = err as BusinessError;
        hilog.warn(LOG_DOMAIN, TAG, 'onReadyChanged threw: code=%{public}d', e.code);
      }
    }
  }

  /** 清理「更新尝试在途期间旧尝试迟到成功」可能残留的旧图标；不会触碰当前 added/ready 状态。 */
  private cleanupPendingStaleIcon(context: common.UIAbilityContext | null): void {
    if (!this.pendingStaleIcon) {
      return;
    }
    this.pendingStaleIcon = false;
    const ctx = context !== null ? context : this.context;
    if (ctx === null) {
      return;
    }
    try {
      statusBarManager.removeFromStatusBar(ctx);
    } catch (_err) {
      // ignore
    }
  }

  /**
   * 注册托盘并返回真实结果：
   * - 已注册：仅同步热键文案并返回 true；
   * - 图标解码失败 / addToStatusBar 报错 / 回调超时：返回 false，不抛异常。
   */
  init(context: common.UIAbilityContext, hotkeyLabel: string, callbacks: TrayCallbacks): Promise<boolean> {
    const seq: number = ++this.opSeq;
    return this.enqueue(async (): Promise<boolean> => {
      if (seq !== this.opSeq) {
        return false;
      }
      this.context = context;
      this.callbacks = callbacks;
      if (this.added) {
        this.lastError = '';
        this.updateHotkeyLabel(hotkeyLabel);
        this.notifyReadyChanged(true);
        return true;
      }

      this.adding = true;
      const whiteIcon = await this.decodeIcon(context, $r('app.media.tray_icon_white').id);
      const blackIcon = await this.decodeIcon(context, $r('app.media.tray_icon_black').id);
      const releaseIcons = (): void => {
        if (whiteIcon) {
          whiteIcon.release().catch(() => {});
        }
        if (blackIcon) {
          blackIcon.release().catch(() => {});
        }
      };
      if (seq !== this.opSeq) {
        // 更新请求已接管/已销毁：释放临时 PixelMap，且不能改动新请求的 adding 状态。
        releaseIcons();
        return false;
      }
      if (!whiteIcon || !blackIcon) {
        releaseIcons();
        this.adding = false;
        this.addAttempted = false;
        this.lastError = '托盘图标加载失败';
        hilog.error(LOG_DOMAIN, TAG, 'tray init aborted: icon decode failed');
        this.cleanupPendingStaleIcon(context);
        return false;
      }

      const item: statusBarManager.StatusBarItem = {
        icons: {
          white: whiteIcon,
          black: blackIcon
        },
        quickOperation: {
          title: '闪搜',
          height: 1,
          abilityName: ''
        },
        statusBarGroupMenu: this.buildMenuGroups(hotkeyLabel)
      };

      try {
        if (!this.listenersBound) {
          statusBarManager.on('statusBarIconClick', this.iconClickListener);
          statusBarManager.on('rightMenuClick', this.rightMenuListener);
          this.listenersBound = true;
        }
        const ok = await this.addToStatusBarWithTimeout(context, item, seq);
        if (seq === this.opSeq) {
          this.adding = false;
        }
        return ok;
      } catch (err) {
        const e = err as BusinessError;
        hilog.error(LOG_DOMAIN, TAG, 'tray init threw: code=%{public}d', e.code);
        if (seq === this.opSeq) {
          this.adding = false;
          this.added = false;
          this.activeAddSeq = 0;
          this.lastError = `托盘注册异常（${e.code}）`;
          this.cleanupPendingStaleIcon(context);
        }
        return false;
      } finally {
        // addToStatusBar 已通过 IPC 序列化图标像素，注册结束后立即释放本地 PixelMap ashmem。
        releaseIcons();
      }
    });
  }

  private addToStatusBarWithTimeout(
    context: common.UIAbilityContext,
    item: statusBarManager.StatusBarItem,
    seq: number
  ): Promise<boolean> {
    return new Promise<boolean>((resolve) => {
      let settled: boolean = false;
      let timer: number = -1;
      const finish = (ok: boolean): void => {
        if (settled) {
          return;
        }
        settled = true;
        if (timer >= 0) {
          clearTimeout(timer);
          timer = -1;
        }
        resolve(ok);
      };

      timer = setTimeout(() => {
        timer = -1;
        if (settled) {
          return;
        }
        // 只有仍是当前最新尝试时才影响就绪状态；已被更新请求/销毁取代的旧超时不能覆盖新状态。
        if (seq === this.opSeq) {
          this.adding = false;
          this.added = false;
          this.activeAddSeq = 0;
          this.lastError = '托盘注册超时';
          hilog.error(LOG_DOMAIN, TAG,
            'addToStatusBar callback timeout after %{public}dms; treat tray as not ready', ADD_CALLBACK_TIMEOUT_MS);
          this.cleanupPendingStaleIcon(context);
        }
        finish(false);
      }, ADD_CALLBACK_TIMEOUT_MS);

      this.addAttempted = true;
      try {
        statusBarManager.addToStatusBar(context, item, (err: BusinessError) => {
          if (err) {
            if (seq === this.opSeq) {
              this.adding = false;
              this.added = false;
              this.activeAddSeq = 0;
              this.lastError = `托盘注册失败（${err.code}）`;
              hilog.error(LOG_DOMAIN, TAG, 'addToStatusBar failed: code=%{public}d msg=%{public}s', err.code, err.message);
              this.cleanupPendingStaleIcon(context);
            } else {
              // 过期尝试的失败回调绝不能清掉更新尝试已经建立的 added/ready 状态。
              hilog.warn(LOG_DOMAIN, TAG,
                'stale addToStatusBar failure ignored: attempt=%{public}d current=%{public}d', seq, this.opSeq);
            }
            finish(false);
            return;
          }
          if (seq === this.opSeq) {
            // 当前最新尝试成功：接管图标并如实记录就绪（含之前超时后迟到的成功）。
            this.pendingStaleIcon = false;
            this.added = true;
            this.adding = false;
            this.addAttempted = true;
            this.activeAddSeq = seq;
            this.lastError = '';
            hilog.info(LOG_DOMAIN, TAG, settled
              ? 'Status bar tray icon registered late (after timeout)'
              : 'Status bar tray icon registered');
            this.notifyReadyChanged(true);
            finish(true);
            return;
          }
          // 过期尝试的迟到成功：
          // - 若更新尝试已成功注册（added=true），图标归更新尝试所有 —— 绝不能 remove，也不能改状态；
          // - 若更新尝试仍在途（adding=true），先记录，等它成功接管或失败/销毁时再清理；
          // - 否则（无更新在途且当前未就绪）清理本次旧尝试遗留的幽灵图标，不触碰 current 状态。
          if (this.added) {
            hilog.info(LOG_DOMAIN, TAG,
              'stale addToStatusBar success ignored; newer registration owns tray (active=%{public}d)', this.activeAddSeq);
            finish(false);
            return;
          }
          if (this.adding) {
            this.pendingStaleIcon = true;
            hilog.warn(LOG_DOMAIN, TAG, 'stale addToStatusBar success while newer add in flight; deferred cleanup');
            finish(false);
            return;
          }
          try {
            statusBarManager.removeFromStatusBar(context);
          } catch (_rmErr) {
            // ignore
          }
          hilog.info(LOG_DOMAIN, TAG, 'stale addToStatusBar success cleaned up; no live owner');
          finish(false);
        });
      } catch (err) {
        const e = err as BusinessError;
        hilog.error(LOG_DOMAIN, TAG, 'addToStatusBar threw: code=%{public}d', e.code);
        if (seq === this.opSeq) {
          this.adding = false;
          this.added = false;
          this.activeAddSeq = 0;
          this.lastError = `托盘注册异常（${e.code}）`;
          this.cleanupPendingStaleIcon(context);
        }
        finish(false);
      }
    });
  }

  updateHotkeyLabel(hotkeyLabel: string): void {
    if (!this.added || !this.context) {
      return;
    }
    try {
      statusBarManager.updateStatusBarMenu(this.context, this.buildMenuGroups(hotkeyLabel), (err: BusinessError) => {
        if (err) {
          hilog.warn(LOG_DOMAIN, TAG, 'updateStatusBarMenu failed: code=%{public}d', err.code);
        }
      });
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(LOG_DOMAIN, TAG, 'updateStatusBarMenu threw: code=%{public}d', e.code);
    }
  }

  destroyAsync(): Promise<void> {
    this.opSeq += 1;
    return this.enqueue(async (): Promise<void> => {
      if (this.listenersBound) {
        try {
          statusBarManager.off('statusBarIconClick', this.iconClickListener);
          statusBarManager.off('rightMenuClick', this.rightMenuListener);
        } catch (_err) {
          // ignore
        }
        this.listenersBound = false;
      }
      const ctx = this.context;
      const cb = this.callbacks;
      const shouldRemove = (this.added || this.adding || this.addAttempted) && ctx !== null;
      this.added = false;
      this.adding = false;
      this.addAttempted = false;
      this.activeAddSeq = 0;
      this.pendingStaleIcon = false;
      this.callbacks = null;
      this.context = null;
      this.lastError = '';
      if (cb && cb.onReadyChanged) {
        try {
          cb.onReadyChanged(false);
        } catch (_err) {
          // ignore
        }
      }
      if (shouldRemove && ctx !== null) {
        try {
          await statusBarManager.removeFromStatusBar(ctx);
          hilog.info(LOG_DOMAIN, TAG, 'Status bar tray icon removed');
        } catch (err) {
          const e = err as BusinessError;
          hilog.warn(LOG_DOMAIN, TAG, 'removeFromStatusBar failed: code=%{public}d', e.code);
        }
      }
    });
  }

  destroy(): void {
    this.destroyAsync();
  }
}
