import { DISPLAY_COUNT_OPTIONS, SCAN_SPINNER_SIZE } from '../common/constants/AppConfig';
import { SEARCH_FILTERS } from '../common/constants/SearchFilters';
import { SORT_MTIME, SORT_NAME, SORT_SIZE } from '../common/constants/SearchKinds';
import { FilterChip } from '../common/model/SearchModels';
import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { formatExtInput } from '../domain/ExtFilter';
import { SearchViewModel } from '../viewmodel/SearchViewModel';

/**
 * 筛选条：所有「影响列表呈现」的控件都在这里。
 *
 * 四组控件，从左到右按「由粗到细」排：
 * 1. 类型胶囊：8 类粗筛，一键切换；
 * 2. 后缀按钮：精确到扩展名的细筛，点开输入；
 * 3. 显示数量：只影响渲染规模，不影响查询；
 * 4. 排序：名称 / 修改时间 / 大小。
 *
 * 状态类信息（结果数、耗时）不在这里 —— 它们去底部状态栏了。
 * 这里的每一个东西都是可操作的，扫视成本低。
 */

@ComponentV2
export struct SearchFilterBar {
  @Require @Param vm: SearchViewModel;

  /** 后缀输入框的草稿值。用 @Local 因为关闭面板时不应影响已生效的过滤。 */
  @Local extDraft: string = '';

  /** 后缀面板是否展开。bindPopup 的受控写法需要显式的开合状态。 */
  @Local extPanelOpen: boolean = false;

  @Builder
  sortMenu() {
    Menu() {
      MenuItem({ content: this.vm.sortOrder.field === SORT_NAME ? '名称  ✓' : '名称' })
        .onClick(() => {
          this.vm.onSortChanged(SORT_NAME);
        })
      MenuItem({ content: this.vm.sortOrder.field === SORT_MTIME ? '修改时间  ✓' : '修改时间' })
        .onClick(() => {
          this.vm.onSortChanged(SORT_MTIME);
        })
      MenuItem({ content: this.vm.sortOrder.field === SORT_SIZE ? '大小  ✓' : '大小' })
        .onClick(() => {
          this.vm.onSortChanged(SORT_SIZE);
        })
    }
  }

  @Builder
  countMenu() {
    Menu() {
      ForEach(DISPLAY_COUNT_OPTIONS, (n: number) => {
        MenuItem({ content: this.vm.displayCount === n ? `${n}  ✓` : `${n}` })
          .onClick(() => {
            this.vm.onDisplayCountChanged(n);
          })
      }, (n: number) => `${n}`)
    }
  }

  /**
   * 后缀输入面板。
   *
   * 放在浮层里而不是底部弹层：输 3 个字符的轻量操作，不该占半屏。
   * 输入即生效（不用点「确定」），但保留一个「清除」用于一键取消。
   */
  @Builder
  extPanel() {
    Column({ space: AppSpace.sm }) {
      Text('后缀过滤')
        .fontSize(AppText.caption)
        .fontColor(AppColor.textSecondary)

      TextInput({ text: this.extDraft, placeholder: '如 pdf、pdf,jpg' })
        .width(220)
        .height(36)
        .fontSize(AppText.body)
        .borderRadius(AppRadius.field)
        .backgroundColor(AppColor.fill)
        .placeholderColor(AppColor.textTertiary)
        .onChange((value: string) => {
          this.extDraft = value;
        })
        .onSubmit(() => {
          this.vm.onExtFilterChanged(this.extDraft);
        })

      Row({ space: AppSpace.sm }) {
        Text('应用')
          .fontSize(AppText.caption)
          .fontColor(AppColor.textEmphasize)
          .height(28)
          .padding({ left: AppSpace.md, right: AppSpace.md })
          .borderRadius(AppRadius.pill)
          .backgroundColor(AppColor.select)
          .onClick(() => {
            this.vm.onExtFilterChanged(this.extDraft);
            this.extPanelOpen = false;
          })

        Text('清除')
          .fontSize(AppText.caption)
          .fontColor(AppColor.textSecondary)
          .height(28)
          .padding({ left: AppSpace.md, right: AppSpace.md })
          .borderRadius(AppRadius.pill)
          .backgroundColor(AppColor.fill)
          .onClick(() => {
            this.extDraft = '';
            this.vm.onExtFilterChanged('');
            this.extPanelOpen = false;
          })
      }
    }
    .padding(AppSpace.md)
    .backgroundColor(AppColor.surface)
    .borderRadius(AppRadius.card)
  }

  build() {
    Row({ space: AppSpace.sm }) {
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

      // 后缀按钮。生效时显示具体值，否则显示「后缀」。
      Text(this.vm.extFilter.length > 0
        ? `后缀: ${formatExtInput(this.vm.extFilter)}`
        : '后缀')
        .fontSize(AppText.caption)
        .fontColor(this.vm.extFilter.length > 0 ? AppColor.textEmphasize : AppColor.textSecondary)
        .maxLines(1)
        .constraintSize({ maxWidth: 140 })
        .height(28)
        .padding({ left: AppSpace.sm, right: AppSpace.sm })
        .borderRadius(AppRadius.pill)
        .backgroundColor(this.vm.extFilter.length > 0 ? AppColor.select : AppColor.fill)
        .hoverEffect(HoverEffect.Highlight)
        .onClick(() => {
          // 打开面板前把当前生效值填进草稿，用户能看到并接着改。
          this.extDraft = formatExtInput(this.vm.extFilter);
          this.extPanelOpen = !this.extPanelOpen;
        })
        .bindPopup(this.extPanelOpen, {
          builder: this.extPanel(),
          placement: Placement.Bottom,
          // 点面板外自动收起，并把状态同步回来。
          onStateChange: (event) => {
            if (!event.isVisible) {
              this.extPanelOpen = false;
            }
          },
        })

      // 显示数量。只影响渲染多少行，不触发重新查询。
      Row({ space: 2 }) {
        Text(`${this.vm.displayCount}`)
          .fontSize(AppText.caption)
          .fontColor(AppColor.textSecondary)
        SymbolGlyph($r('sys.symbol.chevron_down'))
          .fontSize(10)
          .fontColor([AppColor.textTertiary])
      }
      .height(28)
      .padding({ left: AppSpace.sm, right: 6 })
      .borderRadius(AppRadius.pill)
      .backgroundColor(AppColor.fill)
      .hoverEffect(HoverEffect.Highlight)
      .bindMenu(this.countMenu())

      // 排序。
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
      .bindMenu(this.sortMenu())

      // 扫描中仍保留转圈：这是唯一还留在条上的「状态」，因为它在可用性上最重要
      // （按钮置灰的期间用户需要知道为什么）。
      //
      // 后台校准也转圈，但用弱色：它不阻塞任何操作，只是提示「大小/时间还在补」，
      // 抢过「正在扫描」那种强提示的视觉权重会让用户以为又卡住了。
      if (this.vm.scanning) {
        LoadingProgress()
          .width(SCAN_SPINNER_SIZE)
          .height(SCAN_SPINNER_SIZE)
          .color(AppColor.brand)
      } else if (this.vm.calibrating) {
        LoadingProgress()
          .width(SCAN_SPINNER_SIZE)
          .height(SCAN_SPINNER_SIZE)
          .color(AppColor.textTertiary)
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
