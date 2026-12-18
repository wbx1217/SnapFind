import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { isBoundHotkeyLabel } from '../domain/QuickLauncherPolicy';

interface FeatureGuideItem {
  title: string;
  desc: string;
  icon: Resource;
  colors: ResourceColor[];
}

interface SyntaxGuideItem {
  sample: string;
  title: string;
  desc: string;
}

interface ShortcutGuideItem {
  keys: string;
  label: string;
}

const FEATURE_ITEMS: FeatureGuideItem[] = [
  {
    title: '拼音直搜',
    desc: '不切输入法也能搜中文，支持全拼、首字母与常见多音字，命中汉字自动高亮。',
    icon: $r('sys.symbol.textformat'),
    colors: ['#0A59F7', '#38BDF8'],
  },
  {
    title: '拼写容错',
    desc: '少打字或轻微拼错时，仅在无精确命中时自动呈现相似结果兜底；前缀加单引号可切换严格字面模式。',
    icon: $r('sys.symbol.magnifyingglass'),
    colors: ['#7C3AED', '#A78BFA'],
  },
  {
    title: '全局快搜',
    desc: '随时按快捷键唤起悬浮搜索条，关闭主窗默认驻留系统托盘；唤起时按需静默增量同步，可在设置中切换预设热键。',
    icon: $r('sys.symbol.bolt_fill'),
    colors: ['#2563EB', '#60A5FA'],
  },
  {
    title: '空间分布',
    desc: '顶部切换到「空间分布」，用面积透视目录占用，支持滚轮缩放、逐层下钻、切回列表查看目录与直接删除大文件。',
    icon: $r('sys.symbol.externaldrive'),
    colors: ['#059669', '#34D399'],
  },
];

const SYNTAX_ITEMS: SyntaxGuideItem[] = [
  { sample: 'ext:pdf ', title: '按后缀', desc: '限定扩展名，也支持 *.png 写法' },
  { sample: 'size:>100mb ', title: '按大小', desc: '支持 empty、1mb..10mb、>1gb' },
  { sample: 'dm:7d ', title: '按时间', desc: '支持 今天、7d、30d、今年' },
  { sample: '文档/报告', title: '按路径', desc: '用斜杠限定父目录关键词' },
  { sample: "'report", title: '精确字面', desc: '前置单引号，关闭相似结果兜底' },
];

const SEARCH_SHORTCUT_ITEMS: ShortcutGuideItem[] = [
  { keys: 'Ctrl + F', label: '聚焦搜索框' },
  { keys: '↑ / ↓', label: '上下选择文件' },
  { keys: 'Ctrl / Shift + 单击', label: '多选项目（右键批量复制/删除）' },
  { keys: 'Enter', label: '打开选中项' },
  { keys: 'Space', label: '快速预览文件' },
  { keys: 'Ctrl + K', label: '打开快捷动作' },
  { keys: 'Ctrl + C / Ctrl + Shift + C', label: '复制文件 / 复制完整路径' },
  { keys: 'Delete', label: '删除选中项（移至回收站）' },
  { keys: 'Esc', label: '逐级清空条件' },
  { keys: 'Backspace', label: '空框移除胶囊' },
];

const TREEMAP_SHORTCUT_ITEMS: ShortcutGuideItem[] = [
  { keys: '滚轮上 / 下', label: '缩放视图' },
  { keys: '单击', label: '选中项目' },
  { keys: '双击 / Enter', label: '进入目录或打开文件' },
  { keys: '右键', label: '打开菜单（打开 / 预览 / 删除等）' },
  { keys: 'Space', label: '快速预览文件' },
  { keys: 'Backspace', label: '返回上一层' },
  { keys: '0 / Esc', label: '重置缩放或清除分类' },
];

/**
 * 苹果简洁风「使用指南与功能介绍」右侧浮层抽屉：
 * 面向普通用户清晰展示核心搜索能力，同时为进阶用户提供可一键试用的语法速查与桌面快捷键。
 */
@ComponentV2
export struct HelpGuideSheet {
  @Param sheetWidth: number = 460;
  @Param activeHotkeyLabel: string = '';
  @Event onClose: () => void = (): void => {};
  @Event onTrySyntax: (sample: string) => void = (_sample: string): void => {};
  @Event onOpenSettings: () => void = (): void => {};

  @Builder
  private sectionTitle(text: string) {
    Text(text)
      .fontSize(AppText.caption)
      .fontWeight(FontWeight.Medium)
      .fontColor(AppColor.textSecondary)
      .margin({ bottom: 8 })
  }

  @Builder
  private shortcutList(items: ShortcutGuideItem[]) {
    Column({ space: 6 }) {
      ForEach(items, (item: ShortcutGuideItem) => {
        Row() {
          Text(item.label)
            .fontSize(AppText.caption)
            .fontColor(AppColor.textPrimary)
            .layoutWeight(1)
          Text(item.keys)
            .fontSize(AppText.micro)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColor.textSecondary)
            .padding({ left: 8, right: 8, top: 3, bottom: 3 })
            .borderRadius(6)
            .backgroundColor(AppColor.subtleSurface)
            .border({ width: 0.5, color: AppColor.cardBorder })
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 7, bottom: 7 })
        .borderRadius(9)
        .backgroundColor(AppColor.surface)
        .border({ width: 0.5, color: AppColor.cardBorder })
      }, (item: ShortcutGuideItem): string => `${item.keys}:${item.label}`)
    }
  }

  build() {
    Column() {
      // 顶栏：标题 + 关闭按钮
      Row() {
        Column({ space: 2 }) {
          Text('使用指南')
            .fontSize(AppText.title)
            .fontWeight(FontWeight.Bold)
            .fontColor(AppColor.textPrimary)
          Text('搜索能力、进阶语法与快捷操作一览')
            .fontSize(AppText.caption)
            .fontColor(AppColor.textSecondary)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Stack() {
          SymbolGlyph($r('sys.symbol.xmark'))
            .fontSize(14)
            .fontColor([AppColor.iconSecondary])
        }
        .width(30)
        .height(30)
        .borderRadius(15)
        .backgroundColor(AppColor.subtleSurface)
        .hoverEffect(HoverEffect.Highlight)
        .accessibilityText('关闭使用指南')
        .onClick(() => {
          this.onClose();
        })
      }
      .width('100%')
      .padding({ left: AppSpace.lg, right: AppSpace.lg, top: AppSpace.lg, bottom: AppSpace.md })

      Divider().color(AppColor.divider).strokeWidth(0.5)

      Scroll() {
        Column({ space: AppSpace.lg }) {
          // 0. 全局快搜热键速览条
          Row({ space: 10 }) {
            Stack() {
              SymbolGlyph($r('sys.symbol.bolt_fill'))
                .fontSize(15)
                .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                .fontColor(['#2563EB', '#60A5FA'])
            }
            .width(32)
            .height(32)
            .borderRadius(9)
            .backgroundColor(AppColor.select)
            .flexShrink(0)

            Column({ space: 2 }) {
              Row({ space: 6 }) {
                Text('随时按')
                  .fontSize(AppText.caption)
                  .fontColor(AppColor.textSecondary)
                Text(isBoundHotkeyLabel(this.activeHotkeyLabel)
                  ? this.activeHotkeyLabel
                  : '未设置热键')
                  .fontSize(AppText.micro)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(AppColor.textEmphasize)
                  .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                  .borderRadius(6)
                  .backgroundColor(AppColor.rowSelected)
                Text('呼出快搜')
                  .fontSize(AppText.caption)
                  .fontColor(AppColor.textSecondary)
              }
              Text('关闭主窗默认收进右上角托盘，不打扰桌面')
                .fontSize(AppText.micro)
                .fontColor(AppColor.textTertiary)
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            Text('切换热键')
              .fontSize(AppText.caption)
              .fontWeight(FontWeight.Medium)
              .fontColor(AppColor.textEmphasize)
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .borderRadius(8)
              .backgroundColor(AppColor.subtleSurface)
              .hoverEffect(HoverEffect.Highlight)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              .onClick(() => {
                this.onOpenSettings();
              })
          }
          .width('100%')
          .padding(12)
          .borderRadius(AppRadius.card)
          .backgroundColor(AppColor.surface)
          .border({ width: 0.6, color: AppColor.cardBorder })

          // 1. 核心能力
          Column() {
            this.sectionTitle('核心能力')
            Column({ space: 8 }) {
              ForEach(FEATURE_ITEMS, (item: FeatureGuideItem) => {
                Row({ space: 12 }) {
                  Stack() {
                    SymbolGlyph(item.icon)
                      .fontSize(16)
                      .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                      .fontColor(item.colors)
                  }
                  .width(34)
                  .height(34)
                  .borderRadius(9)
                  .backgroundColor(AppColor.subtleSurface)
                  .flexShrink(0)

                  Column({ space: 3 }) {
                    Text(item.title)
                      .fontSize(AppText.body)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(AppColor.textPrimary)
                    Text(item.desc)
                      .fontSize(AppText.caption)
                      .fontColor(AppColor.textSecondary)
                      .lineHeight(18)
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                }
                .width('100%')
                .padding(12)
                .borderRadius(AppRadius.card)
                .backgroundColor(AppColor.surface)
                .border({ width: 0.6, color: AppColor.cardBorder })
                .alignItems(VerticalAlign.Top)
              }, (item: FeatureGuideItem): string => item.title)
            }
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          // 2. 进阶语法（点击示例可直接填入搜索框试用）
          Column() {
            Row() {
              this.sectionTitle('进阶搜索语法')
              Blank()
              Text('点击示例即可试用')
                .fontSize(AppText.micro)
                .fontColor(AppColor.textTertiary)
                .margin({ bottom: 8 })
            }
            .width('100%')

            Column({ space: 6 }) {
              ForEach(SYNTAX_ITEMS, (item: SyntaxGuideItem) => {
                Row({ space: 10 }) {
                  Text(item.sample.trim())
                    .fontSize(AppText.caption)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(AppColor.textPrimary)
                    .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                    .borderRadius(7)
                    .backgroundColor(AppColor.rowSelected)
                    .border({ width: 0.5, color: AppColor.glassBorder })
                    .flexShrink(0)

                  Column({ space: 1 }) {
                    Text(item.title)
                      .fontSize(AppText.caption)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(AppColor.textPrimary)
                    Text(item.desc)
                      .fontSize(AppText.micro)
                      .fontColor(AppColor.textSecondary)
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)

                  SymbolGlyph($r('sys.symbol.chevron_right'))
                    .fontSize(12)
                    .fontColor([AppColor.iconSecondary])
                }
                .width('100%')
                .padding({ left: 10, right: 12, top: 8, bottom: 8 })
                .borderRadius(10)
                .backgroundColor(AppColor.surface)
                .border({ width: 0.6, color: AppColor.cardBorder })
                .hoverEffect(HoverEffect.Highlight)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
                .onClick(() => {
                  this.onTrySyntax(item.sample);
                })
              }, (item: SyntaxGuideItem): string => item.title)
            }
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          // 3. 搜索列表快捷键
          Column() {
            this.sectionTitle('搜索列表快捷键')
            this.shortcutList(SEARCH_SHORTCUT_ITEMS)
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          // 4. 空间分布操作
          Column() {
            this.sectionTitle('空间分布操作')
            this.shortcutList(TREEMAP_SHORTCUT_ITEMS)
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }
        .padding({ left: AppSpace.lg, right: AppSpace.lg, top: AppSpace.md, bottom: AppSpace.xl })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
    }
    .width(this.sheetWidth)
    .height('100%')
    .borderRadius(16)
    .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK, {
      policy: BlurStyleActivePolicy.ALWAYS_ACTIVE,
    })
    .border({ width: 0.6, color: AppColor.glassBorder })
    .shadow({ radius: 28, color: AppColor.sheetShadow, offsetX: -4, offsetY: 0 })
    .clip(true)
  }
}
