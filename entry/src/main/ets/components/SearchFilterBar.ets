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

  @Builder
  private sortMenu() {
    Menu() {
      MenuItem({ content: '智能相关度' })
        .selected(this.vm.sortOrder.field === SORT_RELEVANCE)
        .contentFontColor(this.vm.sortOrder.field === SORT_RELEVANCE ? AppColor.textEmphasize : AppColor.textPrimary)
        .onClick(() => {
          this.onInteract();
          this.vm.onSortChanged(SORT_RELEVANCE);
        })
      MenuItem({
        content: this.vm.sortOrder.field === SORT_MTIME
          ? (this.vm.sortOrder.asc ? '修改时间（最早优先）' : '修改时间（最近优先）')
          : '修改时间',
      })
        .selected(this.vm.sortOrder.field === SORT_MTIME)
        .contentFontColor(this.vm.sortOrder.field === SORT_MTIME ? AppColor.textEmphasize : AppColor.textPrimary)
        .onClick(() => {
          this.onInteract();
          this.vm.onSortChanged(SORT_MTIME);
        })
      MenuItem({
        content: this.vm.sortOrder.field === SORT_NAME
          ? (this.vm.sortOrder.asc ? '名称（A → Z）' : '名称（Z → A）')
          : '名称',
      })
        .selected(this.vm.sortOrder.field === SORT_NAME)
        .contentFontColor(this.vm.sortOrder.field === SORT_NAME ? AppColor.textEmphasize : AppColor.textPrimary)
        .onClick(() => {
          this.onInteract();
          this.vm.onSortChanged(SORT_NAME);
        })
      MenuItem({
        content: this.vm.sortOrder.field === SORT_SIZE
          ? (this.vm.sortOrder.asc ? '大小（最小优先）' : '大小（最大优先）')
          : '大小',
      })
        .selected(this.vm.sortOrder.field === SORT_SIZE)
        .contentFontColor(this.vm.sortOrder.field === SORT_SIZE ? AppColor.textEmphasize : AppColor.textPrimary)
        .onClick(() => {
          this.onInteract();
          this.vm.onSortChanged(SORT_SIZE);
        })
      MenuItemGroup({ header: '常用优先（Frecency）' }) {
        MenuItem({ content: this.vm.frecencyEnabled ? '记录常用排序：已开启' : '记录常用排序：已暂停' })
          .selected(this.vm.frecencyEnabled)
          .onClick(() => {
            this.onInteract();
            this.vm.toggleFrecencyEnabled();
          })
        MenuItem({ content: '清空使用记录' })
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
      MenuItem({ content: '不限大小' })
        .selected(this.vm.activeSizeRaw().length === 0)
        .onClick(() => {
          this.onInteract();
          this.vm.setSizeToken(null);
        })
      MenuItemGroup({ header: '常用分档' }) {
        MenuItem({ content: '空文件 (0 B)' })
          .selected(this.vm.activeSizeRaw() === 'empty')
          .onClick(() => {
            this.onInteract();
            this.vm.setSizeToken('empty');
          })
        MenuItem({ content: '小于 1 MB (0 ~ 1 MB)' })
          .selected(this.vm.activeSizeRaw() === '<1mb')
          .onClick(() => {
            this.onInteract();
            this.vm.setSizeToken('<1mb');
          })
        MenuItem({ content: '较小 (1 ~ 10 MB)' })
          .selected(this.vm.activeSizeRaw() === '1mb..10mb')
          .onClick(() => {
            this.onInteract();
            this.vm.setSizeToken('1mb..10mb');
          })
        MenuItem({ content: '中等 (10 ~ 100 MB)' })
          .selected(this.vm.activeSizeRaw() === '10mb..100mb')
          .onClick(() => {
            this.onInteract();
            this.vm.setSizeToken('10mb..100mb');
          })
        MenuItem({ content: '较大 (100 MB ~ 1 GB)' })
          .selected(this.vm.activeSizeRaw() === '100mb..1gb')
          .onClick(() => {
            this.onInteract();
            this.vm.setSizeToken('100mb..1gb');
          })
        MenuItem({ content: '超大 (> 1 GB)' })
          .selected(this.vm.activeSizeRaw() === '>1gb')
          .onClick(() => {
            this.onInteract();
            this.vm.setSizeToken('>1gb');
          })
      }
    }
  }

  @Builder
  private dmFilterMenu() {
    Menu() {
      MenuItem({ content: '不限时间' })
        .selected(this.vm.activeDmRaw().length === 0)
        .onClick(() => {
          this.onInteract();
          this.vm.setDmToken(null);
        })
      MenuItem({ content: '今天' })
        .selected(this.vm.activeDmRaw() === 'today' || this.vm.activeDmRaw() === '今天')
        .onClick(() => {
          this.onInteract();
          this.vm.setDmToken('today');
        })
      MenuItem({ content: '近 7 天' })
        .selected(this.vm.activeDmRaw() === '7d')
        .onClick(() => {
          this.onInteract();
          this.vm.setDmToken('7d');
        })
      MenuItem({ content: '近 30 天' })
        .selected(this.vm.activeDmRaw() === '30d')
        .onClick(() => {
          this.onInteract();
          this.vm.setDmToken('30d');
        })
      MenuItem({ content: '今年' })
        .selected(this.vm.activeDmRaw() === 'thisyear' || this.vm.activeDmRaw() === '今年')
        .onClick(() => {
          this.onInteract();
          this.vm.setDmToken('thisyear');
        })
    }
  }

  @Builder
  private countMenu() {
    Menu() {
      MenuItemGroup({ header: '显示数量' }) {
        ForEach(DISPLAY_COUNT_OPTIONS, (n: number) => {
          MenuItem({ content: `${n}` })
            .selected(this.vm.displayCount === n)
            .contentFontColor(this.vm.displayCount === n ? AppColor.textEmphasize : AppColor.textPrimary)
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

      // 右侧固定图标区（全窗口尺寸统一纯语义图标，不收缩、不与左侧重叠）
      Row({ space: 6 }) {
        // 大小快捷筛选
        Row({ space: 3 }) {
          SymbolGlyph($r('sys.symbol.externaldrive'))
            .fontSize(13)
            .fontColor([this.vm.activeSizeRaw().length > 0 ? AppColor.brand : AppColor.iconSecondary])
          Text('大小')
            .fontSize(11)
            .fontColor(this.vm.activeSizeRaw().length > 0 ? AppColor.brand : AppColor.textSecondary)
        }
        .height(30)
        .padding({ left: 8, right: 8 })
        .borderRadius(9)
        .backgroundColor(this.vm.activeSizeRaw().length > 0 ? AppColor.select : AppColor.surface)
        .border({ width: 0.5, color: this.vm.activeSizeRaw().length > 0 ? AppColor.brand : AppColor.cardBorder })
        .bindMenu(this.sizeFilterMenu)
        .accessibilityText('按大小筛选')

        // 修改时间快捷筛选
        Row({ space: 3 }) {
          SymbolGlyph($r('sys.symbol.clock'))
            .fontSize(13)
            .fontColor([this.vm.activeDmRaw().length > 0 ? AppColor.brand : AppColor.iconSecondary])
          Text('时间')
            .fontSize(11)
            .fontColor(this.vm.activeDmRaw().length > 0 ? AppColor.brand : AppColor.textSecondary)
        }
        .height(30)
        .padding({ left: 8, right: 8 })
        .borderRadius(9)
        .backgroundColor(this.vm.activeDmRaw().length > 0 ? AppColor.select : AppColor.surface)
        .border({ width: 0.5, color: this.vm.activeDmRaw().length > 0 ? AppColor.brand : AppColor.cardBorder })
        .bindMenu(this.dmFilterMenu)
        .accessibilityText('按修改时间筛选')

        // 排序按钮：语义主图标（时钟/文字/容量）+ 升降序箭头（上/下）
        Row({ space: 3 }) {
          SymbolGlyph(this.sortFieldSymbol())
            .fontSize(15)
            .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
            .fontColor(this.sortFieldColors())
            .symbolEffect(new ReplaceSymbolEffect(EffectScope.WHOLE), this.vm.sortOrder.field)
          SymbolGlyph(this.sortDirectionSymbol())
            .fontSize(12)
            .fontColor([AppColor.iconSecondary])
            .symbolEffect(new ReplaceSymbolEffect(EffectScope.WHOLE), this.vm.sortOrder.asc ? 1 : 0)
        }
        .height(30)
        .padding({ left: 9, right: 8 })
        .borderRadius(9)
        .backgroundColor(AppColor.surface)
        .border({ width: 0.5, color: AppColor.cardBorder })
        .hoverEffect(HoverEffect.Highlight)
        .bindMenu(this.sortMenu)

        // 显示数量按钮：语义列表图标，点击弹出中文数量选择菜单
        Stack() {
          SymbolGlyph($r('sys.symbol.list_bullet'))
            .fontSize(15)
            .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
            .fontColor(['#0284C7', '#38BDF8'])
        }
        .width(30)
        .height(30)
        .borderRadius(9)
        .backgroundColor(AppColor.surface)
        .border({ width: 0.5, color: AppColor.cardBorder })
        .hoverEffect(HoverEffect.Highlight)
        .bindMenu(this.countMenu)
      }
      .flexShrink(0)
    }
    .width('100%')
    .height(38)
    .padding({ left: 4, right: 4 })
    .alignItems(VerticalAlign.Center)
  }
}
