import { SCAN_SPINNER_SIZE } from '../common/constants/AppConfig';
import { SEARCH_FILTERS } from '../common/constants/SearchFilters';
import { FilterChip } from '../common/model/SearchModels';
import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { SearchViewModel } from '../viewmodel/SearchViewModel';

/**
 * 筛选条。
 *
 * 目前是纯色不透明条：玻璃/模糊版本先撤掉，等有确定的目标视觉再单独做。
 * 撤掉之后这里只负责三件事：
 * 1. 选中态用「浅选中底 + 强调文字」，不用整块品牌色——一排彩色胶囊是界面显俗的主要原因；
 * 2. 结果计数并到同一行右端，不再单独占一行灰字；
 * 3. 扫描中右端换成系统转圈 + 「扫描中」，「点了有反应」不靠按钮自己会转。
 */

@ComponentV2
export struct SearchFilterBar {
  @Require @Param vm: SearchViewModel;

  build() {
    Row({ space: AppSpace.md }) {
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

      if (this.vm.scanning) {
        Row({ space: AppSpace.xs }) {
          LoadingProgress()
            .width(SCAN_SPINNER_SIZE)
            .height(SCAN_SPINNER_SIZE)
            .color(AppColor.brand)
          Text('扫描中')
            .fontSize(AppText.caption)
            .fontColor(AppColor.textSecondary)
        }
      } else {
        Text(this.vm.resultMetaLabel())
          .fontSize(AppText.caption)
          .fontColor(AppColor.textTertiary)
      }
    }
    .width('100%')
    .height(48)
    .padding({ left: AppSpace.xl, right: AppSpace.xl })
    // 不透明页面底色：与上方搜索区同色，静止时看不出这是一条独立的条，
    // 滚动时结果行滚到这儿被干净地截断，不会透过去。
    .backgroundColor(AppColor.page)
  }
}
