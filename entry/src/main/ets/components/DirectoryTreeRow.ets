import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { TreeNode } from '../data/model/TreeNode';
import { STATE_CHECKED, STATE_PARTIAL } from '../viewmodel/DirectoryTreeViewModel';

/** 目录树顶层授权根容器行（不可勾选、不可折叠，独立模板避免与子目录行混用复用池）。 */
@ComponentV2
export struct DirectoryTreeRootRow {
  @Require @Param name: string;

  build() {
    Row({ space: AppSpace.sm }) {
      SymbolGlyph($r('sys.symbol.folder'))
        .fontSize(15)
        .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
        .fontColor([AppColor.folderPrimary, AppColor.folderSecondary])
      Text(this.name)
        .fontSize(AppText.body)
        .fontWeight(FontWeight.Medium)
        .fontColor(AppColor.textSecondary)
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .height(38)
    .padding({ left: AppSpace.md, right: AppSpace.md })
    .alignItems(VerticalAlign.Center)
  }
}

/**
 * 目录树普通子目录行：
 * - 独立 @ComponentV2 子组件，通过 @Param 接收 Repeat.virtualScroll() 复用的 TreeNode，
 *   避免 @Builder 按值传参在虚拟滚动复用时无法响应 node 变更导致的错行与缩进异常；
 * - 节点复用时通过 @Monitor('node') 自动复位 hover 态。
 */
@ComponentV2
export struct DirectoryTreeRow {
  @Require @Param node: TreeNode;
  @Event onExpandNode: (node: TreeNode) => void = (): void => {};
  @Event onCheckboxNode: (node: TreeNode) => void = (): void => {};

  @Local hovered: boolean = false;

  @Monitor('node')
  onNodeReused(): void {
    this.hovered = false;
  }

  build() {
    Row() {
      Row() {
        Row().width(Math.max(0, this.node.depth - 1) * 18)

        Stack() {
          if (!this.node.loaded || this.node.hasChildren) {
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(12)
              .fontColor([AppColor.iconSecondary])
              .rotate({ angle: this.node.expanded ? 90 : 0 })
              .animation({ duration: 160, curve: Curve.EaseInOut })
          }
        }
        .width(24)
        .height(24)

        Stack() {
          Stack() {
            if (this.node.checkState === STATE_CHECKED) {
              SymbolGlyph($r('sys.symbol.checkmark'))
                .fontSize(11)
                .fontColor([AppColor.textOnBrand])
            } else if (this.node.checkState === STATE_PARTIAL) {
              SymbolGlyph($r('sys.symbol.minus'))
                .fontSize(11)
                .fontColor([AppColor.textOnBrand])
            }
          }
          .width(18)
          .height(18)
          .borderRadius(AppRadius.checkBox)
          .borderWidth(1.4)
          .borderColor(this.node.checkState === STATE_CHECKED || this.node.checkState === STATE_PARTIAL
            ? AppColor.brand
            : AppColor.iconSecondary)
          .backgroundColor(this.node.checkState === STATE_CHECKED || this.node.checkState === STATE_PARTIAL
            ? AppColor.brand
            : Color.Transparent)
        }
        .width(28)
        .height(28)
        .onClick(() => {
          this.onCheckboxNode(this.node);
        })

        Text(this.node.name)
          .fontSize(AppText.body)
          .fontColor(this.node.blocked ? AppColor.textTertiary : AppColor.textPrimary)
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ left: 6 })

        if (this.node.blocked) {
          Text('已排除')
            .fontSize(11)
            .fontColor(AppColor.textTertiary)
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(6)
            .backgroundColor(AppColor.surface)
            .border({ width: 0.5, color: AppColor.cardBorder })
            .margin({ left: AppSpace.xs })
        }
      }
      .width('100%')
      .height(38)
      .padding({ left: AppSpace.sm, right: AppSpace.md })
      .borderRadius(8)
      .backgroundColor(this.hovered ? AppColor.hover : Color.Transparent)
      .alignItems(VerticalAlign.Center)
      .onHover((isHover: boolean) => {
        this.hovered = isHover;
      })
      .onClick(() => {
        this.onExpandNode(this.node);
      })
    }
    .width('100%')
    .padding({ left: AppSpace.xs, right: AppSpace.xs })
  }
}
