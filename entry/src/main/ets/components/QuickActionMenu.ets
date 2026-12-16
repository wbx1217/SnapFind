import { AppColor, AppRadius } from '../common/theme/AppTheme';
import { QuickActionItem } from '../viewmodel/QuickSearchViewModel';

/**
 * 快速搜索窗次级动作浮层（Ctrl+K 或右键唤起，Raycast Action Panel 风格）。
 */
@ComponentV2
export struct QuickActionMenu {
  @Param @Require actions: QuickActionItem[];
  @Param selectedIndex: number = 0;
  @Event onSelectIndex: (idx: number) => void = () => {};
  @Event onExecute: (actionKey: string) => void = () => {};
  @Event onClose: () => void = () => {};

  build() {
    Column({ space: 2 }) {
      ForEach(this.actions, (act: QuickActionItem, idx: number) => {
        Row({ space: 10 }) {
          SymbolGlyph(act.icon)
            .fontSize(14)
            .fontColor([act.danger ? AppColor.danger : AppColor.iconPrimary])

          Text(act.label)
            .fontSize(12.5)
            .fontWeight(FontWeight.Medium)
            .fontColor(act.danger ? AppColor.danger : AppColor.textPrimary)
            .layoutWeight(1)

          if (act.shortcut.length > 0) {
            Text(act.shortcut)
              .fontSize(11)
              .fontColor(AppColor.textTertiary)
          }
        }
        .width('100%')
        .height(32)
        .padding({ left: 10, right: 10 })
        .borderRadius(6)
        .backgroundColor(this.selectedIndex === idx ? AppColor.rowSelected : Color.Transparent)
        .alignItems(VerticalAlign.Center)
        .onHover((hovering: boolean) => {
          if (hovering) {
            this.onSelectIndex(idx);
          }
        })
        .onClick(() => {
          this.onExecute(act.key);
        })
      }, (act: QuickActionItem) => act.key)
    }
    .width(220)
    .padding(6)
    .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
    .borderRadius(AppRadius.card)
    .border({ width: 0.5, color: AppColor.cardBorder })
    .shadow({ radius: 20, color: AppColor.sheetShadow, offsetX: 0, offsetY: 6 })
  }
}
