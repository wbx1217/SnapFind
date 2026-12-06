import { AppColor, AppText } from '../common/theme/AppTheme';

/**
 * 顶栏 HDS 一体化索引状态 / 重新扫描微胶囊：
 * - 扫描中 / 校验中：统一的呼吸闪烁小绿点 + 「扫描中」/「校验中」纵向平滑切换；
 * - 就绪态：小绿点收敛常亮 + 「共 N 项」；
 * - 鼠标悬浮（非扫描态）：3D 纵向翻页翻出极简纯文字「重新扫描」（HDS 磨砂质感 + 柔和微影，无冗余图标）。
 */
@ComponentV2
export struct IndexStatusPill {
  @Param authorized: boolean = false;
  @Param scanning: boolean = false;
  @Param calibrating: boolean = false;
  @Param indexedCount: number = 0;
  @Param onRescan: () => void = (): void => {};

  @Local hovered: boolean = false;
  @Local pulseOn: boolean = true;
  private pulseTimer: number = -1;

  aboutToAppear(): void {
    this.syncPulseTimer();
  }

  aboutToDisappear(): void {
    this.stopPulseTimer();
  }

  @Monitor('scanning', 'calibrating')
  onBusyChanged(): void {
    this.syncPulseTimer();
    if (this.scanning && this.hovered) {
      this.hovered = false;
    }
  }

  private isBusy(): boolean {
    return this.scanning || this.calibrating;
  }

  private syncPulseTimer(): void {
    if (this.isBusy()) {
      if (this.pulseTimer < 0) {
        this.pulseOn = true;
        this.pulseTimer = setInterval((): void => {
          this.getUIContext().animateTo({ duration: 540, curve: Curve.EaseInOut }, () => {
            this.pulseOn = !this.pulseOn;
          });
        }, 580) as number;
      }
    } else {
      this.stopPulseTimer();
      this.pulseOn = true;
    }
  }

  private stopPulseTimer(): void {
    if (this.pulseTimer >= 0) {
      clearInterval(this.pulseTimer);
      this.pulseTimer = -1;
    }
  }

  private canFlipToRescan(): boolean {
    return this.authorized && !this.scanning && this.hovered;
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      // 正面：统一小绿点（扫描/校验期呼吸闪烁，就绪期常亮）+ 状态文案平滑切换
      Row({ space: 7 }) {
        Stack() {
          if (this.isBusy()) {
            Circle()
              .width(12)
              .height(12)
              .fill('rgba(34, 197, 94, 0.26)')
              .scale({ x: this.pulseOn ? 1.22 : 0.72, y: this.pulseOn ? 1.22 : 0.72 })
              .opacity(this.pulseOn ? 0.9 : 0.16)
          }
          Circle()
            .width(7)
            .height(7)
            .fill('#22C55E')
            .opacity(this.isBusy() ? (this.pulseOn ? 1.0 : 0.42) : 1.0)
        }
        .width(13)
        .height(13)

        if (this.scanning) {
          Text('扫描中')
            .fontSize(AppText.caption)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColor.textPrimary)
            .transition(
              TransitionEffect.OPACITY
                .combine(TransitionEffect.translate({ y: 6 }))
                .animation({ duration: 200, curve: Curve.EaseOut })
            )
        } else if (this.calibrating) {
          Text('校验中')
            .fontSize(AppText.caption)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColor.textPrimary)
            .transition(
              TransitionEffect.OPACITY
                .combine(TransitionEffect.translate({ y: 6 }))
                .animation({ duration: 200, curve: Curve.EaseOut })
            )
        } else {
          Text(`共 ${this.indexedCount} 项`)
            .fontSize(AppText.caption)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColor.textPrimary)
            .transition(
              TransitionEffect.OPACITY
                .combine(TransitionEffect.translate({ y: 6 }))
                .animation({ duration: 220, curve: Curve.EaseOut })
            )
        }
      }
      .justifyContent(FlexAlign.Center)
      .opacity(this.canFlipToRescan() ? 0 : 1)
      .rotate({ x: 1, y: 0, z: 0, angle: this.canFlipToRescan() ? 88 : 0 })
      .translate({ y: this.canFlipToRescan() ? -9 : 0 })
      .animation({ duration: 220, curve: Curve.EaseOut })

      // 背面：鼠标悬浮翻页显示的极简纯文字「重新扫描」
      Text('重新扫描')
        .fontSize(AppText.caption)
        .fontWeight(FontWeight.Medium)
        .letterSpacing(0.4)
        .fontColor(AppColor.textPrimary)
        .opacity(this.canFlipToRescan() ? 1 : 0)
        .rotate({ x: 1, y: 0, z: 0, angle: this.canFlipToRescan() ? 0 : -88 })
        .translate({ y: this.canFlipToRescan() ? 0 : 9 })
        .animation({ duration: 220, curve: Curve.EaseOut })
    }
    .constraintSize({ minWidth: 102 })
    .height(32)
    .padding({ left: 13, right: 13 })
    .borderRadius(16)
    .backgroundColor(this.canFlipToRescan() ? AppColor.surface : AppColor.fill)
    .backgroundBlurStyle(this.canFlipToRescan() ? BlurStyle.COMPONENT_THIN : BlurStyle.NONE)
    .border({
      width: 0.6,
      color: this.canFlipToRescan() ? 'rgba(0, 0, 0, 0.12)' : AppColor.divider,
    })
    .shadow(this.canFlipToRescan()
      ? { radius: 10, color: 'rgba(0, 0, 0, 0.08)', offsetY: 2 }
      : { radius: 0, color: Color.Transparent, offsetY: 0 })
    .clip(true)
    .opacity(this.authorized ? 1.0 : 0.42)
    .enabled(this.authorized && !this.scanning)
    .animation({ duration: 200, curve: Curve.EaseOut })
    .onHover((isHover: boolean) => {
      if (!this.authorized || this.scanning) {
        this.hovered = false;
        return;
      }
      this.hovered = isHover;
    })
    .onClick(() => {
      if (!this.authorized || this.scanning) {
        return;
      }
      this.hovered = false;
      this.onRescan();
    })
  }
}
