import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';

/**
 * 首次启动授权引导弹窗（鸿蒙 UI Design Kit 磨砂玻璃质感 + 动效）：
 * - 在拉起系统文件选择器之前先向用户说明授权原因与操作步骤；
 * - 选择「暂不授权」关闭弹窗正常进入应用，主界面空态与顶栏均提供一键授权入口；
 * - 选择「前往授权」拉起系统目录授权，授权成功后自动进入索引范围确认与搜索。
 */
@ComponentV2
export struct AuthGuideModal {
  @Param cancelledOnce: boolean = false;
  @Param authorizing: boolean = false;
  @Param onConfirm: () => void = (): void => {};
  @Param onDismiss: () => void = (): void => {};

  @Local iconBounce: number = 0;
  @Local btnBounce: number = 0;
  private bounceTimer: number = -1;

  aboutToAppear(): void {
    // 弹窗出现时触发一次柔和的符号弹跳动效，吸引焦点
    this.bounceTimer = setTimeout((): void => {
      this.bounceTimer = -1;
      this.iconBounce++;
    }, 160) as number;
  }

  aboutToDisappear(): void {
    if (this.bounceTimer >= 0) {
      clearTimeout(this.bounceTimer);
      this.bounceTimer = -1;
    }
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      // 柔和暗化遮罩，拦截底层所有交互，确保必须授权才能继续使用
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(0, 0, 0, 0.24)')
        .backdropBlur(8)

      // 居中 HDS 磨砂卡片
      Column({ space: AppSpace.lg }) {
        // 顶部语义图标 + 标题
        Column({ space: AppSpace.sm }) {
          Stack() {
            SymbolGlyph($r('sys.symbol.folder'))
              .fontSize(30)
              .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
              .fontColor(['#0A59F7', '#60A5FA'])
              .symbolEffect(
                new BounceSymbolEffect(EffectScope.WHOLE, EffectDirection.UP),
                this.iconBounce
              )
          }
          .width(64)
          .height(64)
          .borderRadius(20)
          .backgroundColor('rgba(10, 89, 247, 0.10)')

          Text('需要授权访问「个人」目录')
            .fontSize(18)
            .fontWeight(FontWeight.Bold)
            .fontColor(AppColor.textPrimary)
            .margin({ top: 4 })

          Text('为实现毫秒级本地文件检索，应用需要读取您个人目录下的文件信息。所有索引与查询均在本地完成，绝不上传任何数据。')
            .fontSize(13)
            .lineHeight(20)
            .fontColor(AppColor.textSecondary)
            .textAlign(TextAlign.Center)
        }
        .width('100%')
        .alignItems(HorizontalAlign.Center)

        // 操作指引小卡片
        Row({ space: 10 }) {
          SymbolGlyph($r('sys.symbol.checkmark'))
            .fontSize(14)
            .fontColor(['#0A59F7'])
          Text('点击「前往授权」后，请在系统窗口中选择「个人」目录并确认；授权一次后永久生效。')
            .fontSize(12)
            .lineHeight(18)
            .fontColor(AppColor.textSecondary)
            .layoutWeight(1)
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 10, bottom: 10 })
        .borderRadius(AppRadius.card)
        .backgroundColor('rgba(10, 89, 247, 0.06)')
        .border({ width: 0.5, color: 'rgba(10, 89, 247, 0.14)' })

        if (this.cancelledOnce) {
          Text('尚未完成目录授权，可重新前往授权，或先「暂不授权」进入应用稍后再开启。')
            .fontSize(12)
            .fontColor(AppColor.warning)
            .textAlign(TextAlign.Center)
            .width('100%')
        }

        // 底部双分层按钮：暂不授权 / 前往授权
        Row({ space: AppSpace.md }) {
          Row() {
            Text('暂不授权')
              .fontSize(AppText.body)
              .fontWeight(FontWeight.Medium)
              .fontColor(AppColor.textSecondary)
          }
          .layoutWeight(1)
          .height(40)
          .borderRadius(20)
          .justifyContent(FlexAlign.Center)
          .backgroundColor(AppColor.fill)
          .enabled(!this.authorizing)
          .opacity(this.authorizing ? 0.5 : 1.0)
          .onClick(() => {
            this.onDismiss();
          })

          Row({ space: 6 }) {
            if (this.authorizing) {
              LoadingProgress()
                .width(16)
                .height(16)
                .color(Color.White)
            } else {
              SymbolGlyph($r('sys.symbol.arrow_up_right'))
                .fontSize(14)
                .fontColor([Color.White])
                .symbolEffect(
                  new BounceSymbolEffect(EffectScope.WHOLE, EffectDirection.UP),
                  this.btnBounce
                )
            }
            Text(this.authorizing ? '等待授权…' : '前往授权')
              .fontSize(AppText.body)
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
          }
          .layoutWeight(1)
          .height(40)
          .borderRadius(20)
          .justifyContent(FlexAlign.Center)
          .linearGradient({
            direction: GradientDirection.Bottom,
            colors: [['#2673FF', 0.0], ['#0A59F7', 1.0]],
          })
          .shadow({ radius: 14, color: 'rgba(10, 89, 247, 0.28)', offsetY: 5 })
          .enabled(!this.authorizing)
          .onClick(() => {
            this.btnBounce++;
            this.onConfirm();
          })
        }
        .width('100%')
      }
      .width(400)
      .padding({ left: 26, right: 26, top: 28, bottom: 24 })
      .borderRadius(24)
      .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
      .border({ width: 0.6, color: AppColor.divider })
      .shadow({ radius: 36, color: 'rgba(0, 0, 0, 0.16)', offsetY: 14 })
      .transition(
        TransitionEffect.OPACITY
          .combine(TransitionEffect.scale({ x: 0.94, y: 0.94 }))
          .animation({ duration: 220, curve: Curve.EaseOut })
      )
    }
    .width('100%')
    .height('100%')
    .transition(
      TransitionEffect.OPACITY.animation({ duration: 180, curve: Curve.EaseOut })
    )
  }
}
