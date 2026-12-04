import { SCAN_SPINNER_SIZE } from '../common/constants/AppConfig';
import { SEARCH_FILTERS } from '../common/constants/SearchFilters';
import { FilterChip } from '../common/model/SearchModels';
import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { SearchViewModel } from '../viewmodel/SearchViewModel';

/**
 * 筛选条：整条是一条系统材质的磨砂玻璃。
 *
 * 用法是 2in1 的正规做法——列表在它下面滚动，内容被材质糊掉，
 * 而不是给整块头部都加玻璃（那样太重，且会让标题栏「一滚就变样」）。
 *
 * 三个克制的地方：
 * 1. 选中态用「浅选中底 + 强调文字」，不用整块品牌色——一排彩色胶囊是界面显俗的主要原因；
 * 2. 结果计数并到同一行右端，不再单独占一行灰字；
 * 3. 扫描中右端换成系统转圈 + 「扫描中」，「点了有反应」不靠按钮自己会转。
 */
/** 玻璃条背后内容的模糊半径。系统标题栏量级在 16~24，再大会糊成一团。 */
const GLASS_BLUR_RADIUS: number = 20;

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
    // 两层配合：半透明底负责「透」，backdropBlur 负责「糊」。
    // 只开 backgroundBlurStyle 时，它自带的遮罩在浅色下几乎全白，
    // 滚过去的内容会被硬切一刀，看着像「行被吃掉」而不是玻璃。
    // 半透明底 + 背景滤镜不依赖材质遮罩：支持模糊的设备出磨砂，
    // 不支持的设备退化成半透明，也不会出现硬切。
    .backgroundColor(AppColor.glass)
    .backdropBlur(GLASS_BLUR_RADIUS)
  }
}
