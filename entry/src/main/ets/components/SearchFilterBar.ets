import { SEARCH_FILTERS } from '../common/constants/SearchFilters';
import { FilterChip } from '../common/model/SearchModels';
import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { SearchViewModel } from '../viewmodel/SearchViewModel';

/**
 * 筛选条。
 *
 * 两个克制的地方：
 * 1. 选中态用「浅选中底 + 强调文字」，不用整块品牌色——一排彩色胶囊是界面显俗的主要原因；
 * 2. 结果计数并到同一行右端，不再单独占一行灰字。
 */
@ComponentV2
export struct SearchFilterBar {
  @Require @Param vm: SearchViewModel;

  build() {
    Row() {
      Scroll() {
        Row({ space: AppSpace.sm }) {
          ForEach(SEARCH_FILTERS, (chip: FilterChip) => {
            Text(chip.label)
              .fontSize(AppText.body)
              .fontColor(this.vm.activeMask === chip.mask ? AppColor.textEmphasize : AppColor.textSecondary)
              .fontWeight(this.vm.activeMask === chip.mask ? FontWeight.Medium : FontWeight.Normal)
              .textAlign(TextAlign.Center)
              .height(32)
              .padding({ left: AppSpace.md, right: AppSpace.md })
              .borderRadius(AppRadius.pill)
              .backgroundColor(this.vm.activeMask === chip.mask ? AppColor.select : Color.Transparent)
              .hoverEffect(HoverEffect.Highlight)
              .onClick(() => {
                this.vm.onFilterChanged(chip.mask);
              })
          }, (chip: FilterChip) => chip.label)
        }
      }
      .layoutWeight(1)
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .align(Alignment.Start)

      Text(this.vm.resultMetaLabel())
        .fontSize(AppText.caption)
        .fontColor(AppColor.textTertiary)
        .margin({ left: AppSpace.md })
    }
    .width('100%')
    .height(32)
    .padding({ left: AppSpace.xl, right: AppSpace.xl })
  }
}
