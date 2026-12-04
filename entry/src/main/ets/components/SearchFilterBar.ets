import { SEARCH_FILTERS } from '../common/constants/SearchFilters';
import { FilterChip } from '../common/model/SearchModels';
import { AppColor, AppSpace, AppText } from '../common/theme/AppTheme';
import { SearchViewModel } from '../viewmodel/SearchViewModel';

@ComponentV2
export struct SearchFilterBar {
  @Require @Param vm: SearchViewModel;

  build() {
    Scroll() {
      Row({ space: AppSpace.sm }) {
        ForEach(SEARCH_FILTERS, (chip: FilterChip) => {
          Text(chip.label)
            .fontSize(AppText.caption)
            .fontColor(this.vm.activeMask === chip.mask ? AppColor.textEmphasize : AppColor.textSecondary)
            .backgroundColor(this.vm.activeMask === chip.mask ? AppColor.select : AppColor.fill)
            .fontWeight(this.vm.activeMask === chip.mask ? FontWeight.Medium : FontWeight.Normal)
            .padding({ left: AppSpace.md, right: AppSpace.md, top: 6, bottom: 6 })
            .borderRadius(14)
            .hoverEffect(HoverEffect.Highlight)
            .onClick(() => {
              this.vm.onFilterChanged(chip.mask);
            })
        }, (chip: FilterChip) => chip.label)
      }
      .padding({ left: AppSpace.xl, right: AppSpace.xl, bottom: AppSpace.md })
    }
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Off)
  }
}
