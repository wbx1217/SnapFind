import { SEARCH_FILTERS } from '../common/constants/SearchFilters';
import { FilterChip } from '../common/model/SearchModels';
import { SearchViewModel } from '../viewmodel/SearchViewModel';

@ComponentV2
export struct SearchFilterBar {
  @Require @Param vm: SearchViewModel;

  build() {
    Scroll() {
      Row({ space: 8 }) {
        ForEach(SEARCH_FILTERS, (chip: FilterChip) => {
          Text(chip.label)
            .fontSize(13)
            .fontColor(this.vm.activeMask === chip.mask ? '#FFFFFF' : '#3B4A5A')
            .backgroundColor(this.vm.activeMask === chip.mask ? '#0A59F7' : '#F1F3F5')
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .borderRadius(14)
            .onClick(() => {
              this.vm.onFilterChanged(chip.mask);
            })
        }, (chip: FilterChip) => chip.label)
      }
      .padding({ left: 20, right: 20, bottom: 10 })
    }
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Off)
  }
}
