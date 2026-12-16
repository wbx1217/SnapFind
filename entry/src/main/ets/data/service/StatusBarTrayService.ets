import { common } from '@kit.AbilityKit';
import { BusinessError, emitter } from '@kit.BasicServicesKit';
import { image } from '@kit.ImageKit';
import { statusBarManager } from '@kit.StatusBarExtensionKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN } from '../../common/constants/AppConfig';

const TAG: string = 'StatusBarTrayService';
const MENU_QUICK_SEARCH: string = 'quick_search';
const MENU_OPEN_MAIN: string = 'open_main';
const MENU_RESCAN: string = 'rescan_index';

export interface TrayCallbacks {
  onOpenMain: () => void;
  onQuickSearch: () => void;
  onRescan: () => void;
}

/**
 * 2in1 PC 系统状态栏（托盘）服务封装。
 *
 * - 使用 24vp（48×48px @2x）纯白/纯黑极简放大镜线框图标，自动适配浅/深壁纸；
 * - 左键点击显示主窗口；
 * - 右键菜单保持精简 3 项（快速搜索 / 打开主窗口 / 重新扫描），退出直接复用系统自带项。
 */
export class StatusBarTrayService {
  private context: common.UIAbilityContext | null = null;
  private callbacks: TrayCallbacks | null = null;
  private added: boolean = false;
  private listenersBound: boolean = false;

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

  private buildMenuGroups(hotkeyLabel: string): statusBarManager.StatusBarGroupMenu[] {
    const quickTitle = hotkeyLabel.length > 0 && hotkeyLabel !== '未绑定'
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

  async init(context: common.UIAbilityContext, hotkeyLabel: string, callbacks: TrayCallbacks): Promise<void> {
    this.context = context;
    this.callbacks = callbacks;
    if (this.added) {
      this.updateHotkeyLabel(hotkeyLabel);
      return;
    }

    const whiteIcon = await this.decodeIcon(context, $r('app.media.tray_icon_white').id);
    const blackIcon = await this.decodeIcon(context, $r('app.media.tray_icon_black').id);
    if (!whiteIcon || !blackIcon) {
      return;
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
      statusBarManager.addToStatusBar(context, item, (err: BusinessError) => {
        if (err) {
          hilog.error(LOG_DOMAIN, TAG, 'addToStatusBar failed: code=%{public}d msg=%{public}s', err.code, err.message);
          return;
        }
        this.added = true;
        hilog.info(LOG_DOMAIN, TAG, 'Status bar tray icon registered');
      });
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, TAG, 'addToStatusBar threw: code=%{public}d', e.code);
    }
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

  destroy(): void {
    if (this.listenersBound) {
      try {
        statusBarManager.off('statusBarIconClick', this.iconClickListener);
        statusBarManager.off('rightMenuClick', this.rightMenuListener);
      } catch (_err) {
        // ignore
      }
      this.listenersBound = false;
    }
    if (this.added && this.context) {
      try {
        statusBarManager.removeFromStatusBar(this.context);
      } catch (_err) {
        // ignore
      }
      this.added = false;
    }
    this.callbacks = null;
    this.context = null;
  }
}
