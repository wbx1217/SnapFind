import { AppColor, AppText } from '../common/theme/AppTheme';

/**
 * 顶栏右侧统一功能按钮（筛选 / 详情 / 范围 / 指南 / 设置共用）：
 * - 静息态：单色中性灰图标 + 次级文字 + 透明底；
 * - 激活态（面板/浮层展开或条件生效）：平滑切为语义多色图标 + 柔和选中底 + ScaleSymbolEffect；
 * - 响应式：窗口窄于阈值时由 `showLabel=false` 统一收敛为紧凑纯图标按钮。
 */
@ComponentV2
export struct TopbarActionButton {
  @Require @Param symbol: Resource;
  @Require @Param label: string;
  @Param showLabel: boolean = true;
  @Param active: boolean = false;
  @Param activeColors: ResourceColor[] = ['#0A59F7', '#60A5FA'];
  @Param accessibilityLabel: string = '';
  @Event onTap: () => void = (): void => {};

  @Local hovered: boolean = false;
  @Local bounceSeq: number = 0;

  /** 激活态或鼠标悬浮时呈现语义多色图标，静息态保持单色中性灰。 */
  private isIconColored(): boolean {
    return this.active || this.hovered;
  }

  build() {
    Row({ space: 4 }) {
      SymbolGlyph(this.symbol)
        .fontSize(14.5)
        .renderingStrategy(
          this.isIconColored()
            ? SymbolRenderingStrategy.MULTIPLE_COLOR
            : SymbolRenderingStrategy.SINGLE
        )
        .fontColor(this.isIconColored() ? this.activeColors : [AppColor.iconSecondary])
        .symbolEffect(
          new BounceSymbolEffect(EffectScope.WHOLE, EffectDirection.UP),
          this.bounceSeq
        )
        .animation({ duration: 140, curve: Curve.EaseOut })

      if (this.showLabel) {
        Text(this.label)
          .fontSize(AppText.caption)
          .fontWeight(this.active ? FontWeight.Medium : FontWeight.Regular)
          .fontColor(this.isIconColored() ? AppColor.textPrimary : AppColor.textSecondary)
          .maxLines(1)
          .animation({ duration: 140, curve: Curve.EaseOut })
      }
    }
    .height(30)
    .padding({ left: this.showLabel ? 7 : 6, right: this.showLabel ? 7 : 6 })
    .borderRadius(8)
    // 使用显式 onHover 管理悬停底色，避免系统 HoverEffect.Highlight 在 animateTo 切换时残留灰底。
    .backgroundColor(this.active ? AppColor.select : (this.hovered ? AppColor.rowHover : Color.Transparent))
    .animation({ duration: 140, curve: Curve.EaseOut })
    .accessibilityText(this.accessibilityLabel.length > 0 ? this.accessibilityLabel : this.label)
    .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
    .onHover((isHover: boolean) => {
      this.hovered = isHover;
    })
    .onClick(() => {
      this.bounceSeq += 1;
      this.onTap();
    })
  }
}
