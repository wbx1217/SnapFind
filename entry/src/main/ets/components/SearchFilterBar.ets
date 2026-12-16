import { SymbolGlyphModifier } from '@kit.ArkUI';
import { DISPLAY_COUNT_OPTIONS } from '../common/constants/AppConfig';
import { KIND_FOLDER, SORT_MTIME, SORT_NAME, SORT_RELEVANCE, SORT_SIZE } from '../common/constants/SearchKinds';
import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { KIND_CATEGORIES, KindCategorySpec } from '../common/util/FileKindIcon';
import { extsMatchMask } from '../domain/ExtTable';
import { SearchViewModel } from '../viewmodel/SearchViewModel';

const CUSTOM_EXT_INPUT_ID: string = 'custom_ext_input';

/**
 * 紧凑筛选与排序工具条：
 * - 左侧：独立裁剪（clip）的可横向滚动后缀胶囊区（窄窗自动在胶囊区内横向滚动，永不与右侧图标重叠）；
 * - 右侧：固定不收缩的纯语义图标按钮（排序 = 语义图标 + 升降序箭头；显示数量 = 列表图标），点击弹出中文菜单。
 */
@ComponentV2
export struct SearchFilterBar {
  @Require @Param vm: SearchViewModel;
  @Event onCustomFocusChange: (focused: boolean) => void = (_focused: boolean): void => {};
  @Event onInteract: () => void = (): void => {};
  @Local customInput: string = '';
  @Local barWidth: number = 680;
  @Local hoverSizeTip: boolean = false;
  @Local hoverDmTip: boolean = false;

  private showButtonLabels(): boolean {
    return this.barWidth >= 600;
  }

  @Monitor('vm.activeMask')
  onCategoryChanged(): void {
    // 切换分类时清空未提交的半截自定义输入，避免跨分类残留。
    if (this.customInput.length > 0) {
      this.customInput = '';
    }
  }

  private basePresets(): string[] {
    const found: KindCategorySpec | undefined = KIND_CATEGORIES.find(
      (c: KindCategorySpec): boolean => c.mask === this.vm.activeMask
    );
    return found !== undefined ? found.presetExts : [];
  }

  /** 仅纯自定义后缀显示删除叉号，避免用户在输入框输入预设后缀（如 mp4）后预设胶囊长出无效叉号。 */
  private isRemovableCustom(ext: string): boolean {
    return this.vm.customExts.includes(ext) && !this.basePresets().includes(ext);
  }

  private currentPresets(): string[] {
    const merged: string[] = this.basePresets().slice();
    // 仅展示与当前分类相容的自定义后缀（例如在「音频」添加的自定义后缀不乱入「视频」栏）。
    for (const c of this.vm.customExts) {
      if (!merged.includes(c) && extsMatchMask([c], this.vm.activeMask)) {
        merged.push(c);
      }
    }
    // 防御兜底：确保任何当前生效的 extFilter 都在胶囊栏可见，杜绝“幽灵过滤”。
    for (const active of this.vm.extFilter) {
      if (!merged.includes(active)) {
        merged.push(active);
      }
    }
    return merged;
  }

  private submitCustom(): void {
    const raw: string = this.customInput.trim();
    if (raw.length === 0) {
      return;
    }
    this.vm.addCustomExt(raw);
    this.customInput = '';
  }

  private sortFieldSymbol(): Resource {
    if (this.vm.sortOrder.field === SORT_RELEVANCE) {
      return $r('sys.symbol.star');
    }
    if (this.vm.sortOrder.field === SORT_NAME) {
      return $r('sys.symbol.textformat');
    }
    if (this.vm.sortOrder.field === SORT_SIZE) {
      return $r('sys.symbol.externaldrive');
    }
    return $r('sys.symbol.clock');
  }

  private sortFieldColors(): ResourceColor[] {
    if (this.vm.sortOrder.field === SORT_RELEVANCE) {
      return ['#0A59F7', '#38BDF8'];
    }
    if (this.vm.sortOrder.field === SORT_NAME) {
      return ['#7C3AED', '#A78BFA'];
    }
    if (this.vm.sortOrder.field === SORT_SIZE) {
      return ['#D97706', '#F59E0B'];
    }
    return ['#0A59F7', '#60A5FA'];
  }

  private sortDirectionSymbol(): Resource {
    return this.vm.sortOrder.asc ? $r('sys.symbol.arrow_up') : $r('sys.symbol.arrow_down');
  }

  private checkIcon(active: boolean): SymbolGlyphModifier | undefined {
    if (!active) {
      return undefined;
    }
    return new SymbolGlyphModifier($r('sys.symbol.checkmark'))
      .fontSize(14)
      .fontColor([AppColor.iconEmphasize]);
  }

  private sizeChipText(): string {
    const raw: string = this.vm.activeSizeRaw();
    if (raw.length === 0) {
      return '大小';
    }
    switch (raw) {
      case 'empty': return '空文件';
      case '<1mb': return '极小';
      case '1mb..10mb': return '中等';
      case '10mb..100mb': return '较大';
      case '100mb..1gb': return '大型';
      case '>1gb': return '超大';
      default: return raw.toUpperCase();
    }
  }

  private dmChipText(): string {
    const raw: string = this.vm.activeDmRaw();
    if (raw.length === 0) {
      return '时间';
    }
    switch (raw) {
      case 'today':
      case '今天':
        return '今天';
      case '7d': return '近 7 天';
      case '30d': return '近 30 天';
      case 'thisyear':
      case '今年':
        return '今年';
      default: return raw;
    }
  }

  private menuTextColor(active: boolean): ResourceColor {
    return active ? AppColor.textEmphasize : AppColor.textPrimary;
  }

  @Builder
  private sortMenu() {
    Menu() {
      MenuItem({
        content: '最相关',
        symbolEndIcon: this.checkIcon(this.vm.sortOrder.field === SORT_RELEVANCE),
      })
        .contentFontColor(this.menuTextColor(this.vm.sortOrder.field === SORT_RELEVANCE))
        .onClick(() => {
          this.onInteract();
          this.vm.onSortChanged(SORT_RELEVANCE);
        })
      MenuItem({
        content: '修改时间',
        labelInfo: this.vm.sortOrder.field === SORT_MTIME
          ? (this.vm.sortOrder.asc ? '最早' : '最近')
          : undefined,
        symbolEndIcon: this.checkIcon(this.vm.sortOrder.field === SORT_MTIME),
      })
        .contentFontColor(this.menuTextColor(this.vm.sortOrder.field === SORT_MTIME))
        .onClick(() => {
          this.onInteract();
          this.vm.onSortChanged(SORT_MTIME);
        })
      MenuItem({
        content: '名称',
        labelInfo: this.vm.sortOrder.field === SORT_NAME
          ? (this.vm.sortOrder.asc ? 'A→Z' : 'Z→A')
          : undefined,
        symbolEndIcon: this.checkIcon(this.vm.sortOrder.field === SORT_NAME),
      })
        .contentFontColor(this.menuTextColor(this.vm.sortOrder.field === SORT_NAME))
        .onClick(() => {
          this.onInteract();
          this.vm.onSortChanged(SORT_NAME);
        })
      MenuItem({
        content: '大小',
        labelInfo: this.vm.sortOrder.field === SORT_SIZE
          ? (this.vm.sortOrder.asc ? '小→大' : '大→小')
          : undefined,
        symbolEndIcon: this.checkIcon(this.vm.sortOrder.field === SORT_SIZE),
      })
        .contentFontColor(this.menuTextColor(this.vm.sortOrder.field === SORT_SIZE))
        .onClick(() => {
          this.onInteract();
          this.vm.onSortChanged(SORT_SIZE);
        })
      MenuItemGroup({ header: '常用优先' }) {
        MenuItem({
          content: '常用度加权',
          symbolEndIcon: this.checkIcon(this.vm.frecencyEnabled),
        })
          .contentFontColor(this.menuTextColor(this.vm.frecencyEnabled))
          .onClick(() => {
            this.onInteract();
            this.vm.toggleFrecencyEnabled();
          })
        MenuItem({ content: '清空使用记录' })
          .contentFontColor(AppColor.textSecondary)
          .onClick(() => {
            this.onInteract();
            this.vm.clearFrecencyHistory();
          })
      }
    }
  }

  @Builder
  private sizeFilterMenu() {
    Menu() {
      MenuItem({
        content: '不限',
        symbolEndIcon: this.checkIcon(this.vm.activeSizeRaw().length === 0),
      })
        .contentFontColor(this.menuTextColor(this.vm.activeSizeRaw().length === 0))
        .onClick(() => {
          this.onInteract();
          this.vm.setSizeToken(null);
        })
      MenuItem({
        content: '空文件',
        labelInfo: '0 B',
        symbolEndIcon: this.checkIcon(this.vm.activeSizeRaw() === 'empty'),
      })
        .contentFontColor(this.menuTextColor(this.vm.activeSizeRaw() === 'empty'))
        .onClick(() => {
          this.onInteract();
          this.vm.setSizeToken('empty');
        })
      MenuItem({
        content: '极小',
        labelInfo: '1 MB 内',
        symbolEndIcon: this.checkIcon(this.vm.activeSizeRaw() === '<1mb'),
      })
        .contentFontColor(this.menuTextColor(this.vm.activeSizeRaw() === '<1mb'))
        .onClick(() => {
          this.onInteract();
          this.vm.setSizeToken('<1mb');
        })
      MenuItem({
        content: '中等',
        labelInfo: '1–10 MB',
        symbolEndIcon: this.checkIcon(this.vm.activeSizeRaw() === '1mb..10mb'),
      })
        .contentFontColor(this.menuTextColor(this.vm.activeSizeRaw() === '1mb..10mb'))
        .onClick(() => {
          this.onInteract();
          this.vm.setSizeToken('1mb..10mb');
        })
      MenuItem({
        content: '较大',
        labelInfo: '10–100 MB',
        symbolEndIcon: this.checkIcon(this.vm.activeSizeRaw() === '10mb..100mb'),
      })
        .contentFontColor(this.menuTextColor(this.vm.activeSizeRaw() === '10mb..100mb'))
        .onClick(() => {
          this.onInteract();
          this.vm.setSizeToken('10mb..100mb');
        })
      MenuItem({
        content: '大型',
        labelInfo: '100 MB–1 GB',
        symbolEndIcon: this.checkIcon(this.vm.activeSizeRaw() === '100mb..1gb'),
      })
        .contentFontColor(this.menuTextColor(this.vm.activeSizeRaw() === '100mb..1gb'))
        .onClick(() => {
          this.onInteract();
          this.vm.setSizeToken('100mb..1gb');
        })
      MenuItem({
        content: '超大',
        labelInfo: '1 GB 以上',
        symbolEndIcon: this.checkIcon(this.vm.activeSizeRaw() === '>1gb'),
      })
        .contentFontColor(this.menuTextColor(this.vm.activeSizeRaw() === '>1gb'))
        .onClick(() => {
          this.onInteract();
          this.vm.setSizeToken('>1gb');
        })
    }
  }

  @Builder
  private dmFilterMenu() {
    Menu() {
      MenuItem({
        content: '不限',
        symbolEndIcon: this.checkIcon(this.vm.activeDmRaw().length === 0),
      })
        .contentFontColor(this.menuTextColor(this.vm.activeDmRaw().length === 0))
        .onClick(() => {
          this.onInteract();
          this.vm.setDmToken(null);
        })
      MenuItem({
        content: '今天',
        symbolEndIcon: this.checkIcon(this.vm.activeDmRaw() === 'today' || this.vm.activeDmRaw() === '今天'),
      })
        .contentFontColor(this.menuTextColor(this.vm.activeDmRaw() === 'today' || this.vm.activeDmRaw() === '今天'))
        .onClick(() => {
          this.onInteract();
          this.vm.setDmToken('today');
        })
      MenuItem({
        content: '近 7 天',
        symbolEndIcon: this.checkIcon(this.vm.activeDmRaw() === '7d'),
      })
        .contentFontColor(this.menuTextColor(this.vm.activeDmRaw() === '7d'))
        .onClick(() => {
          this.onInteract();
          this.vm.setDmToken('7d');
        })
      MenuItem({
        content: '近 30 天',
        symbolEndIcon: this.checkIcon(this.vm.activeDmRaw() === '30d'),
      })
        .contentFontColor(this.menuTextColor(this.vm.activeDmRaw() === '30d'))
        .onClick(() => {
          this.onInteract();
          this.vm.setDmToken('30d');
        })
      MenuItem({
        content: '今年',
        symbolEndIcon: this.checkIcon(this.vm.activeDmRaw() === 'thisyear' || this.vm.activeDmRaw() === '今年'),
      })
        .contentFontColor(this.menuTextColor(this.vm.activeDmRaw() === 'thisyear' || this.vm.activeDmRaw() === '今年'))
        .onClick(() => {
          this.onInteract();
          this.vm.setDmToken('thisyear');
        })
    }
  }

  @Builder
  private countMenu() {
    Menu() {
      MenuItemGroup({ header: '每页显示' }) {
        ForEach(DISPLAY_COUNT_OPTIONS, (n: number) => {
          MenuItem({
            content: `${n} 条`,
            symbolEndIcon: this.checkIcon(this.vm.displayCount === n),
          })
            .contentFontColor(this.menuTextColor(this.vm.displayCount === n))
            .onClick(() => {
              this.onInteract();
              this.vm.onDisplayCountChanged(n);
            })
        }, (n: number): string => `${n}`)
      }
    }
  }

  build() {
    Row({ space: AppSpace.sm }) {
      // 固定标签「后缀:」不随横向滚动移出视野
      Text('后缀:')
        .fontSize(AppText.caption)
        .fontColor(AppColor.textTertiary)
        .flexShrink(0)

      // 左侧独立可横向滚动胶囊容器：严格 clip(true) 防止内容溢出遮挡右侧图标按钮
      Row() {
        Scroll() {
          Row({ space: 6 }) {
            if (this.vm.activeMask === KIND_FOLDER) {
              Text('文件夹分类不使用后缀筛选')
                .fontSize(AppText.caption)
                .fontColor(AppColor.textTertiary)
            } else {
              // 「全部」复位胶囊（外层 Row 承接背景与边框，避免直接给 Text 加 border 引起基线偏移）
              Row() {
                Text('全部')
                  .fontSize(AppText.caption)
                  .fontWeight(this.vm.extFilter.length === 0 ? FontWeight.Medium : FontWeight.Regular)
                  .fontColor(this.vm.extFilter.length === 0 ? AppColor.textEmphasize : AppColor.textSecondary)
              }
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .borderRadius(AppRadius.pill)
              .backgroundColor(this.vm.extFilter.length === 0 ? AppColor.select : AppColor.surface)
              .border({
                width: 0.6,
                color: this.vm.extFilter.length === 0 ? AppColor.selectBorder : AppColor.cardBorder,
              })
              .onClick(() => {
                this.onInteract();
                this.vm.clearExts();
              })

              // 动态推荐 + 用户自定义胶囊
              ForEach(this.currentPresets(), (ext: string) => {
                Row({ space: 4 }) {
                  Text(`.${ext}`)
                    .fontSize(AppText.caption)
                    .fontWeight(this.vm.extFilter.includes(ext) ? FontWeight.Medium : FontWeight.Regular)
                    .fontColor(this.vm.extFilter.includes(ext) ? AppColor.textEmphasize : AppColor.textSecondary)

                  if (this.isRemovableCustom(ext)) {
                    Stack() {
                      SymbolGlyph($r('sys.symbol.xmark'))
                        .fontSize(10)
                        .fontColor([this.vm.extFilter.includes(ext) ? AppColor.textEmphasize : AppColor.textTertiary])
                    }
                    .padding({ left: 4, right: 2, top: 2, bottom: 2 })
                    .onClick(() => {
                      this.onInteract();
                      this.vm.removeCustomExt(ext);
                    })
                  }
                }
                .padding({ left: 10, right: this.isRemovableCustom(ext) ? 8 : 10, top: 5, bottom: 5 })
                .borderRadius(AppRadius.pill)
                .backgroundColor(this.vm.extFilter.includes(ext) ? AppColor.select : AppColor.surface)
                .border({
                  width: 0.6,
                  color: this.vm.extFilter.includes(ext) ? AppColor.selectBorder : AppColor.cardBorder,
                })
                .onClick(() => {
                  this.onInteract();
                  this.vm.toggleExt(ext);
                })
              }, (ext: string): string => ext)

              // 内联「+ 自定义后缀」输入框
              Row({ space: 4 }) {
                SymbolGlyph($r('sys.symbol.plus'))
                  .fontSize(11)
                  .fontColor([AppColor.textTertiary])
                TextInput({ text: this.customInput, placeholder: '自定义后缀 回车' })
                  .id(CUSTOM_EXT_INPUT_ID)
                  .width(104)
                  .height(24)
                  .padding(0)
                  .fontSize(11)
                  .placeholderFont({ size: 11 })
                  .placeholderColor(AppColor.textTertiary)
                  .fontColor(AppColor.textPrimary)
                  .backgroundColor(Color.Transparent)
                  .copyOption(CopyOptions.LocalDevice)
                  .enterKeyType(EnterKeyType.Done)
                  .onChange((val: string) => {
                    this.customInput = val;
                  })
                  .onSubmit(() => {
                    this.submitCustom();
                  })
                  .onFocus(() => {
                    this.onCustomFocusChange(true);
                  })
                  .onBlur(() => {
                    this.onCustomFocusChange(false);
                  })
              }
              .height(26)
              .padding({ left: 8, right: 8 })
              .borderRadius(13)
              .backgroundColor(AppColor.surface)
              .border({ width: 0.8, color: AppColor.divider, style: BorderStyle.Dashed })
              .onClick(() => {
                try {
                  this.getUIContext().getFocusController().requestFocus(CUSTOM_EXT_INPUT_ID);
                } catch (_err) {
                  // ignore
                }
              })
            }
          }
          .padding({ right: 6 })
        }
        .width('100%')
        .height('100%')
        .scrollable(ScrollDirection.Horizontal)
        .align(Alignment.Start)
        .scrollBar(BarState.Off)
      }
      .layoutWeight(1)
      .height(34)
      .clip(true)

      Divider()
        .vertical(true)
        .height(16)
        .strokeWidth(0.5)
        .color(AppColor.divider)
        .flexShrink(0)

      // 条件筛选区（大小 / 时间）：宽窗显示「图标 + 文字」，窄窗优雅收起为纯图标
      Row({ space: 6 }) {
        Row({ space: 5 }) {
          SymbolGlyph($r('sys.symbol.externaldrive'))
            .fontSize(14)
            .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
            .fontColor(this.vm.activeSizeRaw().length > 0 ? [AppColor.brand, '#60A5FA'] : ['#D97706', '#F59E0B'])
          if (this.showButtonLabels()) {
            Text(this.sizeChipText())
              .fontSize(AppText.caption)
              .fontWeight(this.vm.activeSizeRaw().length > 0 ? FontWeight.Medium : FontWeight.Regular)
              .fontColor(this.vm.activeSizeRaw().length > 0 ? AppColor.textEmphasize : AppColor.textSecondary)
              .maxLines(1)
          }
        }
        .height(30)
        .padding({ left: this.showButtonLabels() ? 9 : 8, right: this.showButtonLabels() ? 10 : 8 })
        .borderRadius(9)
        .backgroundColor(this.vm.activeSizeRaw().length > 0 ? AppColor.select : AppColor.surface)
        .border({
          width: this.vm.activeSizeRaw().length > 0 ? 0.8 : 0.6,
          color: this.vm.activeSizeRaw().length > 0 ? AppColor.selectBorder : AppColor.cardBorder,
        })
        .hoverEffect(HoverEffect.Highlight)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
        .onHover((isHover: boolean) => {
          this.hoverSizeTip = isHover && !this.showButtonLabels();
        })
        .bindPopup(this.hoverSizeTip, {
          message: this.vm.activeSizeRaw().length > 0 ? `大小: ${this.sizeChipText()}` : '按大小筛选',
          placement: Placement.Bottom,
          enableArrow: true,
          focusable: false,
          mask: false,
          autoCancel: true,
          onStateChange: (e) => {
            if (!e.isVisible) {
              this.hoverSizeTip = false;
            }
          },
        })
        .bindMenu(this.sizeFilterMenu)
        .accessibilityText('按大小筛选')

        Row({ space: 5 }) {
          SymbolGlyph($r('sys.symbol.clock'))
            .fontSize(14)
            .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
            .fontColor(this.vm.activeDmRaw().length > 0 ? [AppColor.brand, '#60A5FA'] : ['#059669', '#34D399'])
          if (this.showButtonLabels()) {
            Text(this.dmChipText())
              .fontSize(AppText.caption)
              .fontWeight(this.vm.activeDmRaw().length > 0 ? FontWeight.Medium : FontWeight.Regular)
              .fontColor(this.vm.activeDmRaw().length > 0 ? AppColor.textEmphasize : AppColor.textSecondary)
              .maxLines(1)
          }
        }
        .height(30)
        .padding({ left: this.showButtonLabels() ? 9 : 8, right: this.showButtonLabels() ? 10 : 8 })
        .borderRadius(9)
        .backgroundColor(this.vm.activeDmRaw().length > 0 ? AppColor.select : AppColor.surface)
        .border({
          width: this.vm.activeDmRaw().length > 0 ? 0.8 : 0.6,
          color: this.vm.activeDmRaw().length > 0 ? AppColor.selectBorder : AppColor.cardBorder,
        })
        .hoverEffect(HoverEffect.Highlight)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
        .onHover((isHover: boolean) => {
          this.hoverDmTip = isHover && !this.showButtonLabels();
        })
        .bindPopup(this.hoverDmTip, {
          message: this.vm.activeDmRaw().length > 0 ? `时间: ${this.dmChipText()}` : '按修改时间筛选',
          placement: Placement.Bottom,
          enableArrow: true,
          focusable: false,
          mask: false,
          autoCancel: true,
          onStateChange: (e) => {
            if (!e.isVisible) {
              this.hoverDmTip = false;
            }
          },
        })
        .bindMenu(this.dmFilterMenu)
        .accessibilityText('按修改时间筛选')
      }
      .flexShrink(0)

      Divider()
        .vertical(true)
        .height(16)
        .strokeWidth(0.5)
        .color(AppColor.divider)
        .flexShrink(0)

      // 视图控制区（排序 + 显示）：宽窗带简洁文字，与筛选区以竖线隔开
      Row({ space: 6 }) {
        Row({ space: 4 }) {
          SymbolGlyph(this.sortFieldSymbol())
            .fontSize(14)
            .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
            .fontColor(this.sortFieldColors())
            .symbolEffect(new ReplaceSymbolEffect(EffectScope.WHOLE), this.vm.sortOrder.field)
          if (this.showButtonLabels()) {
            Text('排序')
              .fontSize(AppText.caption)
              .fontColor(AppColor.textSecondary)
              .maxLines(1)
          }
          SymbolGlyph(this.sortDirectionSymbol())
            .fontSize(11)
            .fontColor([AppColor.iconSecondary])
            .symbolEffect(new ReplaceSymbolEffect(EffectScope.WHOLE), this.vm.sortOrder.asc ? 1 : 0)
        }
        .height(30)
        .padding({ left: 9, right: 8 })
        .borderRadius(9)
        .backgroundColor(AppColor.surface)
        .border({ width: 0.6, color: AppColor.cardBorder })
        .hoverEffect(HoverEffect.Highlight)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
        .bindMenu(this.sortMenu)
        .accessibilityText('排序方式')

        Row({ space: 5 }) {
          SymbolGlyph($r('sys.symbol.list_bullet'))
            .fontSize(14)
            .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
            .fontColor(['#0284C7', '#38BDF8'])
          if (this.showButtonLabels()) {
            Text('显示')
              .fontSize(AppText.caption)
              .fontColor(AppColor.textSecondary)
              .maxLines(1)
          }
        }
        .height(30)
        .padding({ left: this.showButtonLabels() ? 9 : 8, right: this.showButtonLabels() ? 10 : 8 })
        .borderRadius(9)
        .backgroundColor(AppColor.surface)
        .border({ width: 0.6, color: AppColor.cardBorder })
        .hoverEffect(HoverEffect.Highlight)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
        .bindMenu(this.countMenu)
        .accessibilityText('每页显示数量')
      }
      .flexShrink(0)
    }
    .width('100%')
    .height(38)
    .padding({ left: 4, right: 4 })
    .alignItems(VerticalAlign.Center)
    .onAreaChange((_oldArea: Area, newArea: Area) => {
      const w: number = Number(newArea.width);
      if (w > 0 && Math.abs(w - this.barWidth) >= 2) {
        this.barWidth = w;
      }
    })
  }
}
