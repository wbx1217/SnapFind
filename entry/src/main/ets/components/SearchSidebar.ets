import { KIND_ALL } from '../common/constants/SearchKinds';
import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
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
  /** 空间分布模式：分类/目录项只联动 TreemapViewModel，不改列表筛选。 */
  @Param treemapMode: boolean = false;
  @Param treemapMask: number = KIND_ALL;
  @Param treemapRoot: string = '';
  @Event onInteract: () => void = (): void => {};
  @Event onEditScope: () => void = (): void => {};
  @Event onTreemapCategory: (mask: number) => void = (_mask: number): void => {};
  @Event onTreemapRoot: (path: string) => void = (_path: string): void => {};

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
                    .fontWeight(
                      (this.treemapMode ? this.treemapRoot === rootPath : this.vm.activeRootPath === rootPath)
                        ? FontWeight.Medium
                        : FontWeight.Regular
                    )
                    .fontColor(
                      (this.treemapMode ? this.treemapRoot === rootPath : this.vm.activeRootPath === rootPath)
                        ? AppColor.textEmphasize
                        : AppColor.textSecondary
                    )
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                }
                .width('100%')
                .height(32)
                .padding({ left: AppSpace.sm, right: AppSpace.sm })
                .borderRadius(8)
                .accessibilityText(rootPath)
                .backgroundColor(
                  (this.treemapMode ? this.treemapRoot === rootPath : this.vm.activeRootPath === rootPath)
                    ? AppColor.select
                    : (this.hoveredRootPath === rootPath ? AppColor.hover : Color.Transparent)
                )
                .border({
                  width: (this.treemapMode ? this.treemapRoot === rootPath : this.vm.activeRootPath === rootPath)
                    ? 0.6
                    : 0,
                  color: AppColor.selectBorder,
                })
                .onHover((isHover: boolean) => {
                  if (isHover) {
                    this.hoveredRootPath = rootPath;
                  } else if (this.hoveredRootPath === rootPath) {
                    this.hoveredRootPath = '';
                  }
                })
                .onClick(() => {
                  this.onInteract();
                  if (this.treemapMode) {
                    this.onTreemapRoot(rootPath);
                  } else {
                    this.vm.toggleRootFilter(rootPath);
                  }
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

      // 空间模式专属：键位提示收敛在左下角，不新增底部状态栏。
      if (this.treemapMode) {
        Column({ space: 4 }) {
          Text('快捷操作')
            .fontSize(AppText.micro)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColor.textTertiary)
            .width('100%')
          this.keyRow('滚轮上 / 下', '缩放')
          this.keyRow('单击', '选中项目')
          this.keyRow('双击 / Enter', '进入或打开')
          this.keyRow('右键', '文件菜单')
          this.keyRow('Space', '快速预览')
          this.keyRow('Backspace', '返回上一层')
        }
        .width('100%')
        .padding({ left: 10, right: 10, top: 8, bottom: 8 })
        .borderRadius(AppRadius.card)
        .backgroundColor(AppColor.subtleSurface)
        .border({ width: 0.6, color: AppColor.cardBorder })
      }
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
  private keyRow(key: string, action: string) {
    Row() {
      Text(key)
        .fontSize(10.5)
        .fontColor(AppColor.textSecondary)
        .maxLines(1)
        .padding({ left: 5, right: 5, top: 1, bottom: 1 })
        .borderRadius(4)
        .backgroundColor(AppColor.surface)
        .border({ width: 0.5, color: AppColor.cardBorder })
      Text(action)
        .fontSize(AppText.micro)
        .fontColor(AppColor.textTertiary)
        .maxLines(1)
        .layoutWeight(1)
        .textAlign(TextAlign.End)
    }
    .width('100%')
    .height(22)
    .alignItems(VerticalAlign.Center)
  }

  private isCategoryActive(mask: number): boolean {
    return this.treemapMode ? this.treemapMask === mask : this.vm.activeMask === mask;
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
          this.isCategoryActive(cat.mask)
        )
      Text(cat.label)
        .fontSize(AppText.body)
        .fontWeight(this.isCategoryActive(cat.mask) ? FontWeight.Medium : FontWeight.Regular)
        .fontColor(this.isCategoryActive(cat.mask) ? AppColor.textEmphasize : AppColor.textPrimary)
        .layoutWeight(1)
    }
    .width('100%')
    .height(36)
    .padding({ left: AppSpace.sm, right: AppSpace.sm })
    .borderRadius(10)
    .backgroundColor(
      this.isCategoryActive(cat.mask)
        ? AppColor.select
        : (this.hoveredMask === cat.mask ? AppColor.hover : Color.Transparent)
    )
    .border({
      width: this.isCategoryActive(cat.mask) ? 0.6 : 0,
      color: AppColor.selectBorder,
    })
    .onHover((isHover: boolean) => {
      this.hoveredMask = isHover ? cat.mask : -1;
    })
    .onClick(() => {
      this.onInteract();
      if (this.treemapMode) {
        this.onTreemapCategory(cat.mask);
      } else {
        this.vm.onFilterChanged(cat.mask);
      }
    })
  }
}
