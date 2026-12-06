import { DISPLAY_COUNT_OPTIONS } from '../common/constants/AppConfig';
import { KIND_FOLDER, SORT_MTIME, SORT_NAME, SORT_SIZE } from '../common/constants/SearchKinds';
import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { KIND_CATEGORIES, KindCategorySpec } from '../common/util/FileKindIcon';
import { SearchViewModel } from '../viewmodel/SearchViewModel';

/**
 * 紧凑筛选与排序工具条：
 * - 左侧：随智能分类动态切换的快捷后缀胶囊（支持多选 OR）+ 内联「+ 自定义后缀」输入框；
 * - 右侧：排序切换菜单 + 显示数量菜单。
 */
@ComponentV2
export struct SearchFilterBar {
  @Require @Param vm: SearchViewModel;
  @Local customInput: string = '';

  private currentPresets(): string[] {
    const found: KindCategorySpec | undefined = KIND_CATEGORIES.find(
      (c: KindCategorySpec): boolean => c.mask === this.vm.activeMask
    );
    const base: string[] = found !== undefined ? found.presetExts : [];
    const merged: string[] = base.slice();
    for (const c of this.vm.customExts) {
      if (!merged.includes(c)) {
        merged.push(c);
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

  @Builder
  private sortMenu() {
    Menu() {
      MenuItem({ content: '修改时间（最近 / 最早）' })
        .selected(this.vm.sortOrder.field === SORT_MTIME)
        .onClick(() => {
          this.vm.onSortChanged(SORT_MTIME);
        })
      MenuItem({ content: '名称（A→Z / Z→A）' })
        .selected(this.vm.sortOrder.field === SORT_NAME)
        .onClick(() => {
          this.vm.onSortChanged(SORT_NAME);
        })
      MenuItem({ content: '大小（最大 / 最小）' })
        .selected(this.vm.sortOrder.field === SORT_SIZE)
        .onClick(() => {
          this.vm.onSortChanged(SORT_SIZE);
        })
    }
  }

  @Builder
  private countMenu() {
    Menu() {
      ForEach(DISPLAY_COUNT_OPTIONS, (n: number) => {
        MenuItem({ content: `最多 ${n} 项` })
          .selected(this.vm.displayCount === n)
          .onClick(() => {
            this.vm.onDisplayCountChanged(n);
          })
      }, (n: number): string => `${n}`)
    }
  }

  build() {
    Row({ space: AppSpace.sm }) {
      // 左侧：后缀胶囊条（可横向滚动避免窄窗折行）
      Scroll() {
        Row({ space: 6 }) {
          Text('后缀:')
            .fontSize(AppText.caption)
            .fontColor(AppColor.textTertiary)

          if (this.vm.activeMask === KIND_FOLDER) {
            Text('文件夹分类不使用后缀筛选')
              .fontSize(AppText.caption)
              .fontColor(AppColor.textTertiary)
          } else {
            // 「全部」复位胶囊
            Text('全部')
              .fontSize(AppText.caption)
              .fontWeight(this.vm.extFilter.length === 0 ? FontWeight.Medium : FontWeight.Regular)
              .fontColor(this.vm.extFilter.length === 0 ? AppColor.textEmphasize : AppColor.textSecondary)
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .borderRadius(AppRadius.pill)
              .backgroundColor(this.vm.extFilter.length === 0 ? AppColor.select : AppColor.fill)
              .onClick(() => {
                this.vm.clearExts();
              })

            // 动态推荐 + 用户自定义胶囊
            ForEach(this.currentPresets(), (ext: string) => {
              Row({ space: 4 }) {
                Text(`.${ext}`)
                  .fontSize(AppText.caption)
                  .fontWeight(this.vm.extFilter.includes(ext) ? FontWeight.Medium : FontWeight.Regular)
                  .fontColor(this.vm.extFilter.includes(ext) ? AppColor.textEmphasize : AppColor.textSecondary)

                if (this.vm.customExts.includes(ext)) {
                  SymbolGlyph($r('sys.symbol.xmark'))
                    .fontSize(10)
                    .fontColor([this.vm.extFilter.includes(ext) ? AppColor.textEmphasize : AppColor.textTertiary])
                    .onClick(() => {
                      this.vm.removeCustomExt(ext);
                    })
                }
              }
              .padding({ left: 10, right: this.vm.customExts.includes(ext) ? 8 : 10, top: 5, bottom: 5 })
              .borderRadius(AppRadius.pill)
              .backgroundColor(this.vm.extFilter.includes(ext) ? AppColor.select : AppColor.fill)
              .onClick(() => {
                this.vm.toggleExt(ext);
              })
            }, (ext: string): string => ext)

            // 内联「+ 自定义后缀」输入框
            Row({ space: 4 }) {
              SymbolGlyph($r('sys.symbol.plus'))
                .fontSize(11)
                .fontColor([AppColor.textTertiary])
              TextInput({ text: this.customInput, placeholder: '自定义后缀 回车' })
                .width(104)
                .height(24)
                .padding(0)
                .fontSize(11)
                .placeholderFont({ size: 11 })
                .placeholderColor(AppColor.textTertiary)
                .fontColor(AppColor.textPrimary)
                .backgroundColor(Color.Transparent)
                .enterKeyType(EnterKeyType.Done)
                .onChange((val: string) => {
                  this.customInput = val;
                })
                .onSubmit(() => {
                  this.submitCustom();
                })
            }
            .height(26)
            .padding({ left: 8, right: 8 })
            .borderRadius(13)
            .backgroundColor(AppColor.surface)
            .border({ width: 0.8, color: AppColor.divider, style: BorderStyle.Dashed })
          }
        }
      }
      .scrollable(ScrollDirection.Horizontal)
      .align(Alignment.Start)
      .scrollBar(BarState.Off)
      .layoutWeight(1)

      // 右侧：排序 + 显示数量
      Row({ space: 6 }) {
        Row({ space: 4 }) {
          Text(this.vm.sortOrder.label())
            .fontSize(AppText.caption)
            .fontColor(AppColor.textPrimary)
          SymbolGlyph($r('sys.symbol.chevron_down'))
            .fontSize(11)
            .fontColor([AppColor.iconSecondary])
        }
        .height(28)
        .padding({ left: 10, right: 8 })
        .borderRadius(8)
        .backgroundColor(AppColor.surface)
        .border({ width: 0.5, color: AppColor.divider })
        .bindMenu(this.sortMenu)

        Row({ space: 4 }) {
          Text(`${this.vm.displayCount}项`)
            .fontSize(AppText.caption)
            .fontColor(AppColor.textSecondary)
          SymbolGlyph($r('sys.symbol.chevron_down'))
            .fontSize(11)
            .fontColor([AppColor.iconSecondary])
        }
        .height(28)
        .padding({ left: 8, right: 8 })
        .borderRadius(8)
        .backgroundColor(AppColor.surface)
        .border({ width: 0.5, color: AppColor.divider })
        .bindMenu(this.countMenu)
      }
    }
    .width('100%')
    .height(38)
    .padding({ left: 4, right: 4 })
  }
}
