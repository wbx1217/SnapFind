import { DISPLAY_COUNT_OPTIONS } from '../common/constants/AppConfig';
import { AppColor, AppRadius } from '../common/theme/AppTheme';
import { HOTKEY_PRESETS, HotkeySpec } from '../domain/QuickLauncherPolicy';
import { QuickLauncherCoordinator } from '../data/service/QuickLauncherCoordinator';

/**
 * 闪搜偏好设置抽屉（纯 ArkUI V2）：
 * - 快速搜索热键：从精选预设组合中一键切换（文字变蓝 + 右侧蓝色对勾）；预设-only，不提供自定义录制；
 * - 「关闭主窗口时隐藏到托盘」开关：仅决定主窗 × 行为，托盘图标始终常驻；
 * - 托盘注册失败时在此明确提示并允许重试，绝不让用户误以为可安全隐藏到托盘。
 */
@ComponentV2
export struct LauncherSettingsSheet {
  @Param sheetWidth: number = 380;
  @Param displayCount: number = 100;
  @Param canRebuildIndex: boolean = false;
  @Param indexBusy: boolean = false;
  @Event onClose: () => void = () => {};
  @Event onDisplayCountChange: (n: number) => void = () => {};
  @Event onRebuildIndex: () => void = () => {};

  @Local activeHotkeyLabel: string = QuickLauncherCoordinator.getActiveHotkeyLabel();
  @Local usingNonDefault: boolean = QuickLauncherCoordinator.isUsingNonDefaultHotkey();
  @Local closeToTray: boolean = QuickLauncherCoordinator.isCloseToTrayEnabled();
  @Local trayReady: boolean = QuickLauncherCoordinator.isTrayReady();
  @Local trayRetrying: boolean = false;
  @Local feedbackText: string = '';
  @Local feedbackIsError: boolean = false;
  @Local switching: boolean = false;
  private disposed: boolean = false;
  private traySyncTimer: number = -1;

  aboutToAppear(): void {
    this.disposed = false;
    this.syncFromCoordinator();
    // 冷启动时托盘注册可能仍在进行；若此刻尚未就绪，稍后再回读一次真实状态，避免误报不可用。
    if (!this.trayReady) {
      this.traySyncTimer = setTimeout(() => {
        this.traySyncTimer = -1;
        if (!this.disposed) {
          this.syncFromCoordinator();
        }
      }, 2200);
    }
  }

  aboutToDisappear(): void {
    this.disposed = true;
    if (this.traySyncTimer >= 0) {
      clearTimeout(this.traySyncTimer);
      this.traySyncTimer = -1;
    }
  }

  private syncFromCoordinator(): void {
    this.activeHotkeyLabel = QuickLauncherCoordinator.getActiveHotkeyLabel();
    this.usingNonDefault = QuickLauncherCoordinator.isUsingNonDefaultHotkey();
    this.closeToTray = QuickLauncherCoordinator.isCloseToTrayEnabled();
    this.trayReady = QuickLauncherCoordinator.isTrayReady();
  }

  /** 应用选中的预设热键；失败时自动保留原热键并给出清晰反馈。 */
  private async applySpec(spec: HotkeySpec): Promise<void> {
    if (this.switching || spec.label === this.activeHotkeyLabel) {
      return;
    }
    this.switching = true;
    try {
      const res = await QuickLauncherCoordinator.updateCustomHotkey(spec);
      this.syncFromCoordinator();
      if (res.ok) {
        this.feedbackIsError = false;
        this.feedbackText = `已切换为 ${spec.label}`;
      } else {
        this.feedbackIsError = true;
        this.feedbackText = res.errorMessage ? res.errorMessage : '热键注册失败，已保留原热键';
      }
    } finally {
      this.switching = false;
    }
  }

  /** 恢复默认：仅在默认候选真正注册成功后清空自定义；失败则回滚并保留原热键。 */
  private async handleResetHotkey(): Promise<void> {
    if (this.switching) {
      return;
    }
    this.switching = true;
    try {
      const res = await QuickLauncherCoordinator.resetDefaultHotkey();
      this.syncFromCoordinator();
      if (res.ok && res.activeSpec) {
        this.feedbackIsError = false;
        this.feedbackText = `已恢复默认 ${res.activeSpec.label}`;
      } else {
        this.feedbackIsError = true;
        this.feedbackText = res.errorMessage ? res.errorMessage : '恢复默认热键失败，已保留原热键';
      }
    } finally {
      this.switching = false;
    }
  }

  private async handleToggleCloseToTray(enabled: boolean): Promise<void> {
    this.closeToTray = enabled;
    try {
      await QuickLauncherCoordinator.setCloseToTray(enabled);
    } finally {
      // 开启时可能重新尝试注册托盘；完成后回读真实 trayReady 与偏好。
      this.syncFromCoordinator();
    }
  }

  private async retryTray(): Promise<void> {
    if (this.trayRetrying) {
      return;
    }
    this.trayRetrying = true;
    try {
      await QuickLauncherCoordinator.retryTrayRegistration();
    } finally {
      this.trayRetrying = false;
      this.syncFromCoordinator();
    }
  }

  private traySubtitle(): string {
    if (this.closeToTray) {
      return '保持内存索引后台常驻，随时通过全局热键秒搜。';
    }
    return '关闭主窗口将直接退出应用，同时移除系统托盘图标。';
  }

  build() {
    Column() {
      // 顶栏
      Row() {
        Text('偏好设置')
          .fontSize(15)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColor.textPrimary)
        Blank()
        Stack() {
          SymbolGlyph($r('sys.symbol.xmark'))
            .fontSize(13)
            .fontColor([AppColor.iconSecondary])
        }
        .width(28)
        .height(28)
        .borderRadius(8)
        .hoverEffect(HoverEffect.Highlight)
        .onClick(() => {
          this.onClose();
        })
      }
      .width('100%')
      .height(52)
      .padding({ left: 20, right: 16 })
      .alignItems(VerticalAlign.Center)

      Divider().strokeWidth(0.5).color(AppColor.divider)

      Scroll() {
        Column({ space: 22 }) {
          // 全局快速搜索热键（预设组合一键切换）
          Column({ space: 12 }) {
            Row() {
              Text('快速搜索热键')
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .fontColor(AppColor.textPrimary)
              Blank()
              if (this.usingNonDefault) {
                Text('恢复默认')
                  .fontSize(12)
                  .fontColor(AppColor.textEmphasize)
                  .hoverEffect(HoverEffect.Highlight)
                  .onClick(() => {
                    this.handleResetHotkey();
                  })
              }
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)

            Text('在任意桌面或应用中按下所选组合键，立即唤起或收起悬浮搜索框。从以下预设组合中选择。')
              .fontSize(12)
              .fontColor(AppColor.textSecondary)
              .lineHeight(18)

            // 预设热键列表（文字变蓝 + 右侧蓝色对勾，简洁直观）
            Column({ space: 6 }) {
              ForEach(HOTKEY_PRESETS, (preset: HotkeySpec) => {
                Row() {
                  Text(preset.label)
                    .fontSize(13)
                    .fontWeight(this.activeHotkeyLabel === preset.label ? FontWeight.Medium : FontWeight.Normal)
                    .fontColor(this.activeHotkeyLabel === preset.label ? AppColor.textEmphasize : AppColor.textPrimary)
                    .layoutWeight(1)

                  if (this.activeHotkeyLabel === preset.label) {
                    SymbolGlyph($r('sys.symbol.checkmark'))
                      .fontSize(14)
                      .fontColor([AppColor.textEmphasize])
                  }
                }
                .width('100%')
                .height(38)
                .padding({ left: 12, right: 12 })
                .borderRadius(AppRadius.field)
                .backgroundColor(AppColor.rowHover)
                .border({
                  width: 0.6,
                  color: this.activeHotkeyLabel === preset.label ? AppColor.selectBorder : AppColor.cardBorder
                })
                .alignItems(VerticalAlign.Center)
                .hoverEffect(HoverEffect.Highlight)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
                .onClick(() => {
                  this.applySpec(preset);
                })
              }, (preset: HotkeySpec) => preset.label)
            }
            .width('100%')

            if (this.feedbackText.length > 0) {
              Text(this.feedbackText)
                .fontSize(11.5)
                .fontColor(this.feedbackIsError ? AppColor.danger : AppColor.success)
                .lineHeight(17)
            }
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Divider().strokeWidth(0.5).color(AppColor.divider)

          // 系统托盘常驻
          Column({ space: 10 }) {
            Row({ space: 12 }) {
              Column({ space: 4 }) {
                Text('关闭主窗口时隐藏到托盘')
                  .fontSize(13)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(AppColor.textPrimary)
                Text(this.traySubtitle())
                  .fontSize(12)
                  .fontColor(AppColor.textSecondary)
                  .lineHeight(17)
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              Toggle({ type: ToggleType.Switch, isOn: this.closeToTray })
                .selectedColor(AppColor.brand)
                .onChange((isOn: boolean) => {
                  this.handleToggleCloseToTray(isOn);
                })
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)

            if (this.closeToTray && !this.trayReady) {
              Row({ space: 8 }) {
                Text('系统托盘暂不可用，关闭主窗口将直接退出。')
                  .fontSize(11.5)
                  .fontColor(AppColor.danger)
                  .lineHeight(16)
                  .layoutWeight(1)
                Text(this.trayRetrying ? '重试中…' : '重试')
                  .fontSize(11.5)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(AppColor.textEmphasize)
                  .padding({ left: 6, right: 6, top: 3, bottom: 3 })
                  .borderRadius(6)
                  .hoverEffect(HoverEffect.Highlight)
                  .onClick(() => {
                    this.retryTray();
                  })
              }
              .width('100%')
              .padding({ left: 10, right: 10, top: 8, bottom: 8 })
              .borderRadius(8)
              .backgroundColor(AppColor.rowHover)
              .border({ width: 0.5, color: AppColor.cardBorder })
              .alignItems(VerticalAlign.Center)
            }
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Divider().strokeWidth(0.5).color(AppColor.divider)

          // 列表显示上限（从主筛选条收拢至此，保持搜索主界面克制简洁）
          Column({ space: 10 }) {
            Row({ space: 12 }) {
              Column({ space: 4 }) {
                Text('列表显示上限')
                  .fontSize(13)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(AppColor.textPrimary)
                Text('单次搜索结果列表中最多展示的条目数。')
                  .fontSize(12)
                  .fontColor(AppColor.textSecondary)
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
            }
            .width('100%')

            Row({ space: 6 }) {
              ForEach(DISPLAY_COUNT_OPTIONS, (n: number) => {
                Text(`${n} 条`)
                  .fontSize(12)
                  .fontWeight(this.displayCount === n ? FontWeight.Medium : FontWeight.Regular)
                  .fontColor(this.displayCount === n ? AppColor.textEmphasize : AppColor.textSecondary)
                  .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                  .borderRadius(8)
                  .backgroundColor(this.displayCount === n ? AppColor.rowSelected : AppColor.rowHover)
                  .border({
                    width: 0.5,
                    color: this.displayCount === n ? AppColor.glassBorder : AppColor.cardBorder
                  })
                  .hoverEffect(HoverEffect.Highlight)
                  .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                  .onClick(() => {
                    this.onDisplayCountChange(n);
                  })
              }, (n: number): string => `${n}`)
            }
            .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Divider().strokeWidth(0.5).color(AppColor.divider)

          // 索引维护：全盘重建（低频兜底入口；左下角刷新默认走增量扫描）
          Column({ space: 10 }) {
            Row({ space: 12 }) {
              Column({ space: 4 }) {
                Text('全盘重建索引')
                  .fontSize(13)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(AppColor.textPrimary)
                Text('左下角刷新默认使用快速增量更新。如遇到老目录文件大小或内容未同步，可在此强制全量重新扫描。')
                  .fontSize(12)
                  .fontColor(AppColor.textSecondary)
                  .lineHeight(17)
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              Text(this.indexBusy ? '扫描中…' : '重建索引')
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.canRebuildIndex ? AppColor.textEmphasize : AppColor.textTertiary)
                .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                .borderRadius(8)
                .backgroundColor(AppColor.rowHover)
                .border({ width: 0.5, color: AppColor.cardBorder })
                .enabled(this.canRebuildIndex)
                .hoverEffect(this.canRebuildIndex ? HoverEffect.Highlight : HoverEffect.None)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                .onClick(() => {
                  if (this.canRebuildIndex) {
                    this.onRebuildIndex();
                  }
                })
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 20, bottom: 20 })
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .layoutWeight(1)
      .align(Alignment.TopStart)
      .scrollBar(BarState.Auto)
    }
    .width(this.sheetWidth)
    .height('100%')
    .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
    .border({ width: { left: 0.5 }, color: AppColor.divider })
    .shadow({ radius: 24, color: AppColor.sheetShadow, offsetX: -4, offsetY: 0 })
  }
}
