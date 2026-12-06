import { AppMaterial } from '../common/theme/AppMaterial';
import { AppColor } from '../common/theme/AppTheme';

/**
 * 顶栏 HDS 双行紧凑重扫 / 索引状态按钮：
 * - 上行：「重新扫描」主操作文案（点击直接触发新一轮扫描，无需悬停翻页）；
 * - 下行：小绿点（扫描/校验期呼吸闪烁，就绪期常亮）+ 小字状态（扫描中 → 校验中 → 共 N 项）平滑切换；
 * - 搭配 `pointLight` 鼠标追光与轻盈高光边框。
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
  }

  private isBusy(): boolean {
    return this.scanning || this.calibrating;
  }

  private canClick(): boolean {
    return this.authorized && !this.isBusy();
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

  build() {
    Column({ space: 1 }) {
      // 上行：固定主操作「重新扫描」
      Text('重新扫描')
        .fontSize(12)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.isBusy() ? AppColor.textTertiary : AppColor.textPrimary)
        .lineHeight(15)

      // 下行：小绿点 + 状态小字（扫描中 / 校验中 / 共 N 项）
      Row({ space: 4 }) {
        Stack() {
          if (this.isBusy()) {
            Circle()
              .width(10)
              .height(10)
              .fill('rgba(34, 197, 94, 0.24)')
              .scale({ x: this.pulseOn ? 1.2 : 0.72, y: this.pulseOn ? 1.2 : 0.72 })
              .opacity(this.pulseOn ? 0.9 : 0.16)
          }
          Circle()
            .width(5.5)
            .height(5.5)
            .fill('#22C55E')
            .opacity(this.isBusy() ? (this.pulseOn ? 1.0 : 0.4) : 1.0)
        }
        .width(10)
        .height(10)

        if (this.scanning) {
          Text('扫描中')
            .fontSize(10)
            .fontColor(AppColor.textEmphasize)
            .lineHeight(13)
            .transition(
              TransitionEffect.OPACITY
                .combine(TransitionEffect.translate({ y: 4 }))
                .animation({ duration: 180, curve: Curve.Smooth })
            )
        } else if (this.calibrating) {
          Text('校验中')
            .fontSize(10)
            .fontColor(AppColor.textEmphasize)
            .lineHeight(13)
            .transition(
              TransitionEffect.OPACITY
                .combine(TransitionEffect.translate({ y: 4 }))
                .animation({ duration: 180, curve: Curve.Smooth })
            )
        } else {
          Text(`共 ${this.indexedCount} 项`)
            .fontSize(10)
            .fontColor(AppColor.textTertiary)
            .lineHeight(13)
            .transition(
              TransitionEffect.OPACITY
                .combine(TransitionEffect.translate({ y: 4 }))
                .animation({ duration: 200, curve: Curve.Smooth })
            )
        }
      }
      .alignItems(VerticalAlign.Center)
    }
    .constraintSize({ minWidth: 88 })
    .height(36)
    .padding({ left: 12, right: 12 })
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .borderRadius(10)
    .backgroundColor((this.hovered && this.canClick()) ? AppColor.hover : AppColor.fill)
    .border({
      width: 0.6,
      color: (this.hovered && this.canClick()) ? AppColor.selectBorder : AppColor.cardBorder,
    })
    .visualEffect(AppMaterial.lightButton())
    .opacity(this.canClick() ? 1.0 : 0.62)
    .enabled(this.canClick())
    .animation({ duration: 150, curve: Curve.Smooth })
    .onHover((isHover: boolean) => {
      this.hovered = isHover;
    })
    .onClick(() => {
      if (!this.canClick()) {
        return;
      }
      this.onRescan();
    })
  }
}
