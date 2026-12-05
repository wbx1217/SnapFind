import { SCAN_SPINNER_SIZE } from '../common/constants/AppConfig';
import { SEARCH_FILTERS } from '../common/constants/SearchFilters';
import { SORT_MTIME, SORT_NAME, SORT_SIZE } from '../common/constants/SearchKinds';
import { FilterChip } from '../common/model/SearchModels';
import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { SearchViewModel } from '../viewmodel/SearchViewModel';

/**
 * 筛选条。
 *
 * 纯色不透明条，负责四件事：
 * 1. 类型胶囊：选中态用「浅选中底 + 强调文字」，不用整块品牌色；
 * 2. 排序下拉：三项（名称/时间/大小），点同一项切换升降序；
 * 3. 结果计数并到同一行右端，截断时显示「300 项（共 1247 项）」；
 * 4. 扫描中右端换成系统转圈 + 「扫描中」。
 *
 * 排序为什么放这里而不是标题栏菜单：它和类型筛选是同一层「结果怎么排布」的
 * 决策，放在一起用户不用在两处找。标题栏留给全局操作（目录、重新扫描）。
 */

@ComponentV2
export struct SearchFilterBar {
  @Require @Param vm: SearchViewModel;

  /** 排序菜单是否展开。用 @Local 因为纯属本组件视觉状态。 */
  @Local sortMenuOpen: boolean = false;

  @Builder
  sortMenu() {
    Menu() {
      MenuItem({ content: this.vm.sortOrder.field === SORT_NAME ? '名称  ✓' : '名称' })
        .onClick(() => {
          this.vm.onSortChanged(SORT_NAME);
          this.sortMenuOpen = false;
        })
      MenuItem({ content: this.vm.sortOrder.field === SORT_MTIME ? '修改时间  ✓' : '修改时间' })
        .onClick(() => {
          this.vm.onSortChanged(SORT_MTIME);
          this.sortMenuOpen = false;
        })
      MenuItem({ content: this.vm.sortOrder.field === SORT_SIZE ? '大小  ✓' : '大小' })
        .onClick(() => {
          this.vm.onSortChanged(SORT_SIZE);
          this.sortMenuOpen = false;
        })
    }
  }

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

      // 排序入口：一个紧凑的下拉标签，显示当前字段与方向。
      // 不用箭头符号（sys.symbol 里没有 arrow_up_arrow_down），改用 chevron_down 表示「可展开」。
      Row({ space: 2 }) {
        Text(this.vm.sortOrder.label())
          .fontSize(AppText.caption)
          .fontColor(this.vm.sortOrder.dependsOnMeta() ? AppColor.textSecondary : AppColor.textEmphasize)
          .maxLines(1)
        SymbolGlyph($r('sys.symbol.chevron_down'))
          .fontSize(10)
          .fontColor([AppColor.textTertiary])
      }
      .height(28)
      .padding({ left: AppSpace.sm, right: 6 })
      .borderRadius(AppRadius.pill)
      .backgroundColor(AppColor.fill)
      .hoverEffect(HoverEffect.Highlight)
      .onClick(() => {
        this.sortMenuOpen = true;
      })
      .bindMenu(this.sortMenu(), {
        onDisappear: () => {
          this.sortMenuOpen = false;
        }
      })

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
          .maxLines(1)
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
