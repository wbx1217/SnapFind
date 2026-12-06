import { AppColor, AppText } from '../common/theme/AppTheme';

/**
 * 顶栏索引状态微胶囊 + 右侧纯图标刷新按钮：
 * - 左：小绿点（扫描/校验期呼吸闪烁，就绪期常亮）+ 单行状态文案（扫描中 → 校验中 → 共 N 项）平滑切换；
 * - 右：独立刷新图标按钮（无文字），点击触发重新扫描并持续顺时针旋转，扫描与校验完成后自动停止；
 * - 扫描或校验期间刷新按钮禁用点击，悬停仅做浅浅过渡并配 `pointLight` 点光源追光。
 */
@ComponentV2
export struct IndexStatusPill {
  @Param authorized: boolean = false;
  @Param scanning: boolean = false;
  @Param calibrating: boolean = false;
  @Param indexedCount: number = 0;
  @Param onRescan: () => void = (): void => {};

  @Local btnHovered: boolean = false;
  @Local pulseOn: boolean = true;
  @Local spinAngle: number = 0;
  private pulseTimer: number = -1;
  private spinTimer: number = -1;

  aboutToAppear(): void {
    this.syncBusyAnimations();
  }

  aboutToDisappear(): void {
    this.stopAllTimers();
  }

  @Monitor('scanning', 'calibrating')
  onBusyChanged(): void {
    this.syncBusyAnimations();
  }

  private isBusy(): boolean {
    return this.scanning || this.calibrating;
  }

  private canClick(): boolean {
    return this.authorized && !this.isBusy();
  }

  private syncBusyAnimations(): void {
    if (this.isBusy()) {
      if (this.pulseTimer < 0) {
        this.pulseOn = true;
        this.pulseTimer = setInterval((): void => {
          this.getUIContext().animateTo({ duration: 540, curve: Curve.EaseInOut }, () => {
            this.pulseOn = !this.pulseOn;
          });
        }, 580) as number;
      }
      if (this.spinTimer < 0) {
        this.stepSpin();
        this.spinTimer = setInterval((): void => {
          this.stepSpin();
        }, 900) as number;
      }
    } else {
      this.stopAllTimers();
      this.pulseOn = true;
    }
  }

  private stepSpin(): void {
    this.getUIContext().animateTo({ duration: 900, curve: Curve.Linear }, () => {
      this.spinAngle += 360;
    });
  }

  private stopAllTimers(): void {
    if (this.pulseTimer >= 0) {
      clearInterval(this.pulseTimer);
      this.pulseTimer = -1;
    }
    if (this.spinTimer >= 0) {
      clearInterval(this.spinTimer);
      this.spinTimer = -1;
    }
  }

  build() {
    // 一体化单胶囊容器：左侧小绿点 + 状态文案，右侧内嵌旋转刷新图标按钮
    Row({ space: 6 }) {
      Row({ space: 6 }) {
        Stack() {
          if (this.isBusy()) {
            Circle()
              .width(12)
              .height(12)
              .fill('rgba(34, 197, 94, 0.24)')
              .scale({ x: this.pulseOn ? 1.2 : 0.72, y: this.pulseOn ? 1.2 : 0.72 })
              .opacity(this.pulseOn ? 0.9 : 0.16)
          }
          Circle()
            .width(6.5)
            .height(6.5)
            .fill('#22C55E')
            .opacity(this.isBusy() ? (this.pulseOn ? 1.0 : 0.4) : 1.0)
        }
        .width(12)
        .height(12)

        if (this.scanning) {
          Text('扫描中')
            .fontSize(AppText.caption)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColor.textEmphasize)
            .transition(
              TransitionEffect.OPACITY
                .combine(TransitionEffect.translate({ y: 4 }))
                .animation({ duration: 180, curve: Curve.Smooth })
            )
        } else if (this.calibrating) {
          Text('校验中')
            .fontSize(AppText.caption)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColor.textEmphasize)
            .transition(
              TransitionEffect.OPACITY
                .combine(TransitionEffect.translate({ y: 4 }))
                .animation({ duration: 180, curve: Curve.Smooth })
            )
        } else {
          Text(`共 ${this.indexedCount} 项`)
            .fontSize(AppText.caption)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColor.textSecondary)
            .transition(
              TransitionEffect.OPACITY
                .combine(TransitionEffect.translate({ y: 4 }))
                .animation({ duration: 200, curve: Curve.Smooth })
            )
        }
      }
      .alignItems(VerticalAlign.Center)

      Divider()
        .vertical(true)
        .height(13)
        .strokeWidth(0.5)
        .color(AppColor.cardBorder)

      // 容器右侧：内嵌刷新图标按钮（扫描/校验期持续顺时针旋转，完成后停止）
      Stack() {
        SymbolGlyph($r('sys.symbol.arrow_clockwise'))
          .fontSize(14)
          .fontColor([this.isBusy() ? AppColor.textEmphasize : AppColor.iconPrimary])
          .rotate({ angle: this.spinAngle })
      }
      .width(24)
      .height(24)
      .borderRadius(7)
      .backgroundColor((this.btnHovered && this.canClick()) ? AppColor.hover : Color.Transparent)
      .opacity(this.canClick() ? 1.0 : 0.55)
      .enabled(this.canClick())
      .animation({ duration: 150, curve: Curve.Smooth })
      .onHover((isHover: boolean) => {
        this.btnHovered = isHover;
      })
      .onClick(() => {
        if (!this.canClick()) {
          return;
        }
        this.onRescan();
      })
    }
    .height(32)
    .padding({ left: 10, right: 4 })
    .borderRadius(10)
    .backgroundColor(AppColor.surface)
    .border({ width: 0.6, color: AppColor.cardBorder })
    .opacity(this.authorized ? 1.0 : 0.45)
    .alignItems(VerticalAlign.Center)
  }
}
