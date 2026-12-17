import { AppColor, AppSpace, AppText } from '../common/theme/AppTheme';
import { SIZE_FILTER_OPTIONS, SizeFilterOption } from '../domain/QueryTokens';
import { SearchViewModel } from '../viewmodel/SearchViewModel';
import { TopbarActionButton } from './TopbarActionButton';

interface DateFilterOption {
  readonly raw: string;
  readonly label: string;
  readonly alias?: string;
}

const DATE_FILTER_OPTIONS: DateFilterOption[] = [
  { raw: '', label: '不限' },
  { raw: 'today', label: '今天', alias: '今天' },
  { raw: '7d', label: '近 7 天' },
  { raw: '30d', label: '近 30 天' },
  { raw: 'thisyear', label: '今年', alias: '今年' },
];

/**
 * 顶栏「筛选」入口（复用 TopbarActionButton + 苹果风紧凑胶囊浮层）：
 * - 点击展开或存在生效筛选时按钮即进入彩色激活态，与同行其余 4 枚按钮行为 100% 一致；
 * - 浮层采用 288vp 紧凑卡片 + 自动换行胶囊网格（文件大小 / 修改日期），一眼扫全、实时组合筛选。
 */
@ComponentV2
export struct SearchFilterButton {
  @Require @Param vm: SearchViewModel;
  @Param showLabel: boolean = true;
  @Event onInteract: () => void = (): void => {};

  @Local popoverOpen: boolean = false;

  private hasActiveFilter(): boolean {
    return this.vm.activeSizeRaw().length > 0 || this.vm.activeDmRaw().length > 0;
  }

  private isDateSelected(opt: DateFilterOption): boolean {
    const cur: string = this.vm.activeDmRaw();
    if (opt.raw.length === 0) {
      return cur.length === 0;
    }
    return cur === opt.raw || (opt.alias !== undefined && cur === opt.alias);
  }

  @Builder
  private filterPopover() {
    Column({ space: 14 }) {
      // 顶栏标题 + 生效时右侧「重置」
      Row() {
        Text('筛选条件')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppColor.textPrimary)
        Blank()
        if (this.hasActiveFilter()) {
          Text('重置')
            .fontSize(AppText.caption)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColor.textEmphasize)
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(6)
            .hoverEffect(HoverEffect.Highlight)
            .onClick(() => {
              this.onInteract();
              this.vm.setSizeToken('');
              this.vm.setDmToken('');
            })
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // 区块 1：文件大小（胶囊网格）
      Column({ space: 8 }) {
        Text('文件大小')
          .fontSize(AppText.micro)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppColor.textTertiary)
          .width('100%')

        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(SIZE_FILTER_OPTIONS, (opt: SizeFilterOption) => {
            Text(opt.label)
              .fontSize(AppText.caption)
              .fontWeight(this.vm.activeSizeRaw() === opt.raw ? FontWeight.Medium : FontWeight.Regular)
              .fontColor(this.vm.activeSizeRaw() === opt.raw ? AppColor.textEmphasize : AppColor.textPrimary)
              .padding({ left: 11, right: 11, top: 6, bottom: 6 })
              .margin({ right: 6, bottom: 6 })
              .borderRadius(8)
              .backgroundColor(this.vm.activeSizeRaw() === opt.raw ? AppColor.select : AppColor.subtleSurface)
              .hoverEffect(HoverEffect.Highlight)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              .onClick(() => {
                this.onInteract();
                this.vm.setSizeToken(opt.raw);
              })
          }, (opt: SizeFilterOption): string => opt.raw.length > 0 ? `sz_${opt.raw}` : 'sz_all')
        }
        .width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)

      // 区块 2：修改日期（胶囊网格）
      Column({ space: 8 }) {
        Text('修改日期')
          .fontSize(AppText.micro)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppColor.textTertiary)
          .width('100%')

        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(DATE_FILTER_OPTIONS, (opt: DateFilterOption) => {
            Text(opt.label)
              .fontSize(AppText.caption)
              .fontWeight(this.isDateSelected(opt) ? FontWeight.Medium : FontWeight.Regular)
              .fontColor(this.isDateSelected(opt) ? AppColor.textEmphasize : AppColor.textPrimary)
              .padding({ left: 11, right: 11, top: 6, bottom: 6 })
              .margin({ right: 6, bottom: 6 })
              .borderRadius(8)
              .backgroundColor(this.isDateSelected(opt) ? AppColor.select : AppColor.subtleSurface)
              .hoverEffect(HoverEffect.Highlight)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              .onClick(() => {
                this.onInteract();
                this.vm.setDmToken(opt.raw);
              })
          }, (opt: DateFilterOption): string => opt.raw.length > 0 ? `dm_${opt.raw}` : 'dm_all')
        }
        .width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
    }
    .width(288)
    .padding({ left: AppSpace.lg, right: AppSpace.lg, top: 14, bottom: 10 })
    .borderRadius(14)
    .border({ width: 0.6, color: AppColor.cardBorder })
  }

  build() {
    Row() {
      TopbarActionButton({
        symbol: $r('sys.symbol.slider_horizontal_2'),
        label: '筛选',
        showLabel: this.showLabel,
        active: this.popoverOpen || this.hasActiveFilter(),
        activeColors: ['#0A59F7', '#60A5FA'],
        accessibilityLabel: '按大小与修改日期筛选',
        onTap: () => {
          this.popoverOpen = !this.popoverOpen;
        },
      })
    }
    .bindPopup(this.popoverOpen, {
      builder: this.filterPopover,
      placement: Placement.BottomRight,
      enableArrow: false,
      radius: 14,
      popupColor: Color.Transparent,
      backgroundBlurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
      autoCancel: true,
      mask: false,
      onStateChange: (e) => {
        if (!e.isVisible) {
          this.popoverOpen = false;
        }
      },
    })
  }
}
