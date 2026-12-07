import { AppColor, AppSpace, AppText } from '../common/theme/AppTheme';
import {
  KIND_CATEGORIES, KindCategorySpec, scanRootColors, scanRootLabel, scanRootSymbol,
} from '../common/util/FileKindIcon';
import { SearchViewModel } from '../viewmodel/SearchViewModel';

/**
 * 左侧鸿蒙 PC 毛玻璃侧边栏：
 * 1. 智能分类（语义多色 SymbolGlyph + 选中缩放动效，「文件夹」排在最后）；
 * 2. 索引目录（桌面/文档/下载独立语义图标，其余自选目录统一文件夹图标）。
 */
@ComponentV2
export struct SearchSidebar {
  @Require @Param vm: SearchViewModel;
  @Param sidebarWidth: number = 216;
  @Event onInteract: () => void = (): void => {};
  @Event onEditScope: () => void = (): void => {};

  @Local hoveredMask: number = -1;
  @Local hoveredRootPath: string = '';

  build() {
    Column() {
      Scroll() {
        Column({ space: AppSpace.lg }) {
          // 区块 1：智能分类
          Column({ space: 2 }) {
            Text('智能分类')
              .fontSize(AppText.caption)
              .fontWeight(FontWeight.Medium)
              .fontColor(AppColor.textTertiary)
              .padding({ left: AppSpace.sm, bottom: AppSpace.xs })
              .width('100%')

            ForEach(KIND_CATEGORIES, (cat: KindCategorySpec) => {
              this.categoryItem(cat)
            }, (cat: KindCategorySpec): string => `${cat.mask}`)
          }
          .width('100%')

          Divider()
            .strokeWidth(0.5)
            .color(AppColor.divider)

          // 区块 2：索引目录
          Column({ space: 4 }) {
            Text('索引目录')
              .fontSize(AppText.caption)
              .fontWeight(FontWeight.Medium)
              .fontColor(AppColor.textTertiary)
              .width('100%')
              .padding({ left: AppSpace.sm, bottom: 2 })

            if (this.vm.scanRoots.length === 0) {
              Text(this.vm.authorized ? '未勾选任何目录' : '尚未授权个人目录')
                .fontSize(AppText.caption)
                .fontColor(AppColor.textTertiary)
                .padding({ left: AppSpace.sm, top: AppSpace.xs })
                .width('100%')
            } else {
              ForEach(this.vm.scanRoots, (rootPath: string) => {
                Row({ space: AppSpace.sm }) {
                  SymbolGlyph(scanRootSymbol(rootPath))
                    .fontSize(16)
                    .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                    .fontColor(scanRootColors(rootPath))
                  Text(scanRootLabel(rootPath))
                    .fontSize(AppText.caption)
                    .fontColor(AppColor.textSecondary)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                }
                .width('100%')
                .height(32)
                .padding({ left: AppSpace.sm, right: AppSpace.sm })
                .borderRadius(8)
                .accessibilityText(rootPath)
                .backgroundColor(this.hoveredRootPath === rootPath ? AppColor.hover : Color.Transparent)
                .onHover((isHover: boolean) => {
                  if (isHover) {
                    this.hoveredRootPath = rootPath;
                  } else if (this.hoveredRootPath === rootPath) {
                    this.hoveredRootPath = '';
                  }
                })
                .onClick(() => {
                  this.onInteract();
                  this.onEditScope();
                })
              }, (rootPath: string): string => rootPath)
            }
          }
          .width('100%')
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
      }
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
      .layoutWeight(1)
    }
    .width(this.sidebarWidth)
    .height('100%')
    .padding(AppSpace.md)
    .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
      policy: BlurStyleActivePolicy.ALWAYS_ACTIVE,
    })
    .border({ width: { right: 0.5 }, color: { right: AppColor.cardBorder } })
  }

  @Builder
  private categoryItem(cat: KindCategorySpec) {
    Row({ space: AppSpace.sm }) {
      SymbolGlyph(cat.symbol)
        .fontSize(17)
        .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
        .fontColor(cat.colors)
        .symbolEffect(
          new ScaleSymbolEffect(EffectScope.WHOLE, EffectDirection.UP),
          this.vm.activeMask === cat.mask
        )
      Text(cat.label)
        .fontSize(AppText.body)
        .fontWeight(this.vm.activeMask === cat.mask ? FontWeight.Medium : FontWeight.Regular)
        .fontColor(this.vm.activeMask === cat.mask ? AppColor.textEmphasize : AppColor.textPrimary)
        .layoutWeight(1)
    }
    .width('100%')
    .height(36)
    .padding({ left: AppSpace.sm, right: AppSpace.sm })
    .borderRadius(10)
    .backgroundColor(
      this.vm.activeMask === cat.mask
        ? AppColor.select
        : (this.hoveredMask === cat.mask ? AppColor.hover : Color.Transparent)
    )
    .border({
      width: this.vm.activeMask === cat.mask ? 0.6 : 0,
      color: AppColor.selectBorder,
    })
    .onHover((isHover: boolean) => {
      this.hoveredMask = isHover ? cat.mask : -1;
    })
    .onClick(() => {
      this.onInteract();
      this.vm.onFilterChanged(cat.mask);
    })
  }
}
