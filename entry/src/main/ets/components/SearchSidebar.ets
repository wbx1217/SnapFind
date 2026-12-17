import { KIND_ALL } from '../common/constants/SearchKinds';
import { AppColor, AppSpace, AppText } from '../common/theme/AppTheme';
import {
  KIND_CATEGORIES, KindCategorySpec, scanRootColors, scanRootLabel, scanRootSymbol,
} from '../common/util/FileKindIcon';
import { SearchViewModel } from '../viewmodel/SearchViewModel';
import { IndexStatusPill } from './IndexStatusPill';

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
  @Event onRescan: () => boolean = (): boolean => true;

  @Local hoveredMask: number = -1;
  @Local hoveredRootPath: string = '';
  @Local rootBounceSeq: number = 0;
  @Local catBounceSeq: number = 0;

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
                    .fontSize(17)
                    .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                    .fontColor(scanRootColors(rootPath))
                    .symbolEffect(
                      new BounceSymbolEffect(EffectScope.WHOLE, EffectDirection.UP),
                      this.isRootActive(rootPath) ? this.rootBounceSeq : 0
                    )
                  Text(scanRootLabel(rootPath))
                    .fontSize(AppText.body)
                    .fontWeight(
                      this.isRootActive(rootPath)
                        ? FontWeight.Medium
                        : FontWeight.Regular
                    )
                    .fontColor(this.isRootActive(rootPath) ? AppColor.textEmphasize : AppColor.textPrimary)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                }
                .width('100%')
                .height(34)
                .padding({ left: AppSpace.sm, right: AppSpace.sm })
                .borderRadius(8)
                .accessibilityText(rootPath)
                .backgroundColor(
                  this.isRootActive(rootPath)
                    ? AppColor.select
                    : (this.hoveredRootPath === rootPath ? AppColor.rowHover : Color.Transparent)
                )
                .animation({ duration: 140, curve: Curve.EaseOut })
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
                .onHover((isHover: boolean) => {
                  if (isHover) {
                    this.hoveredRootPath = rootPath;
                  } else if (this.hoveredRootPath === rootPath) {
                    this.hoveredRootPath = '';
                  }
                })
                .onClick(() => {
                  this.onInteract();
                  this.rootBounceSeq += 1;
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

      // 左下角极简静默状态标：无分割线，仅保留轻留白，悬停才浮现增量刷新入口。
      IndexStatusPill({
        authorized: this.vm.authorized,
        selectedCount: this.vm.selectedCount,
        scanning: this.vm.scanning,
        calibrating: this.vm.calibrating,
        indexedCount: this.vm.indexedCount,
        scanError: this.vm.scanError,
        failedCount: this.vm.failedCount,
        lastScanSucceeded: this.vm.lastScanSucceeded,
        rescanCooldownActive: this.vm.rescanCooldownActive,
        onRescan: (): boolean => this.onRescan(),
      })
        .margin({ top: AppSpace.xs })
    }
    .width(this.sidebarWidth)
    .height('100%')
    .padding({ left: AppSpace.md, right: AppSpace.md, top: AppSpace.md, bottom: AppSpace.sm })
    .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
      policy: BlurStyleActivePolicy.ALWAYS_ACTIVE,
    })
    .border({ width: { right: 0.5 }, color: { right: AppColor.cardBorder } })
  }

  private isCategoryActive(mask: number): boolean {
    return this.treemapMode ? this.treemapMask === mask : this.vm.activeMask === mask;
  }

  private isRootActive(rootPath: string): boolean {
    return this.treemapMode ? this.treemapRoot === rootPath : this.vm.activeRootPath === rootPath;
  }

  @Builder
  private categoryItem(cat: KindCategorySpec) {
    Row({ space: AppSpace.sm }) {
      SymbolGlyph(cat.symbol)
        .fontSize(17)
        .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
        .fontColor(cat.colors)
        .symbolEffect(
          new BounceSymbolEffect(EffectScope.WHOLE, EffectDirection.UP),
          this.isCategoryActive(cat.mask) ? this.catBounceSeq : 0
        )
      Text(cat.label)
        .fontSize(AppText.body)
        .fontWeight(this.isCategoryActive(cat.mask) ? FontWeight.Medium : FontWeight.Regular)
        .fontColor(this.isCategoryActive(cat.mask) ? AppColor.textEmphasize : AppColor.textPrimary)
        .layoutWeight(1)
    }
    .width('100%')
    .height(34)
    .padding({ left: AppSpace.sm, right: AppSpace.sm })
    .borderRadius(8)
    .backgroundColor(
      this.isCategoryActive(cat.mask)
        ? AppColor.select
        : (this.hoveredMask === cat.mask ? AppColor.rowHover : Color.Transparent)
    )
    .animation({ duration: 140, curve: Curve.EaseOut })
    .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
    .onHover((isHover: boolean) => {
      this.hoveredMask = isHover ? cat.mask : -1;
    })
    .onClick(() => {
      this.onInteract();
      this.catBounceSeq += 1;
      if (this.treemapMode) {
        this.onTreemapCategory(cat.mask);
      } else {
        this.vm.onFilterChanged(cat.mask);
      }
    })
  }
}
