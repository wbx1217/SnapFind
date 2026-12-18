import { common } from '@kit.AbilityKit';
import { KIND_FOLDER } from '../common/constants/SearchKinds';
import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { kindSymbol, kindSymbolColors } from '../common/util/FileKindIcon';
import { formatSize } from '../common/util/FormatUtils';
import { ResultItem } from '../data/model/ResultItem';
import { FileActionService } from '../data/service/FileActionService';

/**
 * 右侧可折叠快速预览面板（鸿蒙 UI Design Kit 分级材质 + 官方 SymbolEffect 动效）：
 * - 直接接收 `item` 与 `selectedPath` 作为 @Param，确保点击切换列表行 100% 立即刷新；
 * - Scroll 显式 `.align(Alignment.Top)`，全屏放大时内容稳稳贴顶不漂移；
 * - 第 1 层（打开文件）：品牌蓝微渐变胶囊 + 柔影 + BounceSymbolEffect；
 * - 第 2 层（快速预览）：HDS 毛玻璃拟态胶囊 + 双色分层 eye 图标 + PreviewKit；
 * - 第 3 层（位置 / 复制路径 / 分享）：3 列语义多色动作格，复制路径带 ReplaceSymbolEffect 变绿打勾。
 */
@ComponentV2
export struct PreviewPane {
  @Param item: ResultItem | null = null;
  @Param selectedPath: string = '';
  @Param selectedItems: ResultItem[] = [];
  @Param paneWidth: number = 276;
  @Event onInteract: () => void = (): void => {};
  @Event onRequestDelete: (item: ResultItem) => void = (_item: ResultItem): void => {};
  @Event onBatchCopy: (items: ResultItem[]) => void = (_items: ResultItem[]): void => {};
  @Event onBatchDelete: (items: ResultItem[]) => void = (_items: ResultItem[]): void => {};

  @Local locateBounce: number = 0;
  @Local shareBounce: number = 0;
  @Local copyBounce: number = 0;
  @Local pathHovered: boolean = false;
  private disposed: boolean = false;
  private sharing: boolean = false;

  aboutToDisappear(): void {
    this.disposed = true;
  }

  private hostContext(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private showToast(msg: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: msg, duration: 1600 });
    } catch (_err) {
      // ignore toast error
    }
  }

  private extLabelOf(item: ResultItem): string {
    if ((item.hit.kind & KIND_FOLDER) !== 0) {
      return '文件夹';
    }
    const dot: number = item.hit.name.lastIndexOf('.');
    if (dot > 0 && dot < item.hit.name.length - 1) {
      return item.hit.name.slice(dot + 1).toUpperCase();
    }
    return '文件';
  }

  private subtitleOf(item: ResultItem): string {
    const ext: string = this.extLabelOf(item);
    if ((item.hit.kind & KIND_FOLDER) !== 0) {
      return ext;
    }
    return `${ext} · ${item.shownSize()}`;
  }

  private async handleOpen(item: ResultItem): Promise<void> {
    this.onInteract();
    const isFolder: boolean = item.isFolder;
    if (item.failed || !FileActionService.fileExists(item.path)) {
      this.showToast(isFolder ? '文件夹不存在，可能已被移动或删除' : '文件不存在，可能已被移动或删除');
      return;
    }
    const ok: boolean = await FileActionService.openFile(this.hostContext(), item.path, isFolder);
    if (!ok) {
      this.showToast(isFolder ? '打开文件夹失败' : '未找到可打开此文件的应用');
    }
  }

  private async handlePreview(item: ResultItem): Promise<void> {
    this.onInteract();
    if (item.isFolder) {
      return;
    }
    if (item.failed || !FileActionService.fileExists(item.path)) {
      this.showToast('文件不存在，可能已被移动或删除');
      return;
    }
    const ok: boolean = await FileActionService.previewFile(this.hostContext(), item.path, item.hit.name);
    if (!ok) {
      this.showToast('该文件类型暂不支持系统快速预览');
    }
  }

  private async handleLocate(item: ResultItem): Promise<void> {
    this.onInteract();
    if (item.failed || !FileActionService.fileExists(item.path)) {
      this.showToast(item.isFolder ? '文件夹不存在，可能已被移动或删除' : '文件不存在，可能已被移动或删除');
      return;
    }
    this.locateBounce++;
    const ok: boolean = await FileActionService.locateParent(this.hostContext(), item.path, item.isFolder);
    if (!ok) {
      this.showToast('打开所在目录失败');
    }
  }

  private async handleCopyFile(item: ResultItem): Promise<void> {
    this.onInteract();
    this.copyBounce++;
    const msg: string = await FileActionService.copyFileWithMessage(item.path, item.isFolder, item.failed);
    if (!this.disposed) {
      this.showToast(msg);
    }
  }

  private async handleCopyPath(item: ResultItem): Promise<void> {
    this.onInteract();
    const ok: boolean = await FileActionService.copyPath(item.path);
    if (!this.disposed) {
      this.showToast(ok ? '已复制文件路径' : '复制路径失败');
    }
  }

  private async handleShare(item: ResultItem): Promise<void> {
    this.onInteract();
    if (this.sharing) {
      return;
    }
    if (item.isFolder) {
      this.showToast('暂不支持直接分享文件夹');
      return;
    }
    if (item.failed || !FileActionService.fileExists(item.path)) {
      this.showToast('文件不存在，可能已被移动或删除');
      return;
    }
    this.sharing = true;
    this.shareBounce++;
    try {
      const ok: boolean = await FileActionService.shareFile(this.hostContext(), item.path, item.hit.name);
      if (!ok && !this.disposed) {
        this.showToast('拉起系统分享失败');
      }
    } finally {
      this.sharing = false;
    }
  }

  private batchSummarySubtitle(): string {
    let totalBytes: bigint = 0n;
    let folderCount: number = 0;
    let fileCount: number = 0;
    for (const it of this.selectedItems) {
      if (it.isFolder) {
        folderCount += 1;
      } else {
        fileCount += 1;
        if (it.verified && !it.failed && it.hit.size.length > 0) {
          try {
            const parsed: bigint = BigInt(it.hit.size);
            if (parsed > 0n) {
              totalBytes += parsed;
            }
          } catch (_err) {
            // ignore malformed size string
          }
        }
      }
    }
    const parts: string[] = [];
    if (fileCount > 0) {
      parts.push(`${fileCount} 个文件`);
    }
    if (folderCount > 0) {
      parts.push(`${folderCount} 个文件夹`);
    }
    if (totalBytes > 0n) {
      parts.push(`共 ${formatSize(totalBytes.toString())}`);
    }
    return parts.join(' · ');
  }

  build() {
    Column() {
      if (this.selectedItems.length > 1) {
        Column() {
          Column({ space: AppSpace.md }) {
            Stack() {
              SymbolGlyph($r('sys.symbol.doc_text_on_doc_text'))
                .fontSize(36)
                .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                .fontColor(['#2563EB', '#60A5FA'])
            }
            .width(68)
            .height(68)
            .borderRadius(18)
            .backgroundColor(AppColor.subtleSurface)

            Column({ space: 4 }) {
              Text(`已选 ${this.selectedItems.length} 项`)
                .fontSize(AppText.section)
                .fontWeight(FontWeight.Medium)
                .fontColor(AppColor.textPrimary)
              Text(this.batchSummarySubtitle())
                .fontSize(AppText.micro)
                .fontColor(AppColor.textTertiary)
                .textAlign(TextAlign.Center)
                .maxLines(2)
            }
            .width('100%')
            .alignItems(HorizontalAlign.Center)
          }
          .width('100%')
          .padding({ left: AppSpace.lg, right: AppSpace.lg, top: AppSpace.xl })
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)

          Divider().strokeWidth(0.5).color(AppColor.divider)

          Column({ space: AppSpace.sm }) {
            Row({ space: 6 }) {
              SymbolGlyph($r('sys.symbol.doc_text_on_doc_text'))
                .fontSize(15)
                .fontColor([Color.White])
              Text(`批量复制 ${this.selectedItems.length} 项`)
                .fontSize(AppText.body)
                .fontWeight(FontWeight.Medium)
                .fontColor(Color.White)
            }
            .width('100%')
            .height(36)
            .justifyContent(FlexAlign.Center)
            .borderRadius(10)
            .linearGradient({
              direction: GradientDirection.Bottom,
              colors: [['#3B82F6', 0.0], ['#2563EB', 1.0]],
            })
            .shadow({ radius: 6, color: 'rgba(37, 99, 235, 0.14)', offsetY: 2 })
            .hoverEffect(HoverEffect.Highlight)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
            .onClick(() => {
              this.onInteract();
              this.onBatchCopy(this.selectedItems);
            })

            Row({ space: 6 }) {
              SymbolGlyph($r('sys.symbol.trash'))
                .fontSize(15)
                .fontColor([AppColor.danger])
              Text(`批量删除 ${this.selectedItems.length} 项`)
                .fontSize(AppText.body)
                .fontWeight(FontWeight.Medium)
                .fontColor(AppColor.danger)
            }
            .width('100%')
            .height(36)
            .justifyContent(FlexAlign.Center)
            .borderRadius(10)
            .backgroundColor(AppColor.subtleSurface)
            .border({ width: 0.6, color: AppColor.cardBorder })
            .hoverEffect(HoverEffect.Highlight)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
            .onClick(() => {
              this.onInteract();
              this.onBatchDelete(this.selectedItems);
            })
          }
          .width('100%')
          .padding(AppSpace.md)
        }
        .width('100%')
        .height('100%')
      } else if (this.item === null) {
        Column({ space: AppSpace.sm }) {
          Stack() {
            SymbolGlyph($r('sys.symbol.info_circle'))
              .fontSize(26)
              .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
              .fontColor(['#6366F1', '#A5B4FC'])
          }
          .width(52)
          .height(52)
          .borderRadius(16)
          .backgroundColor(AppColor.select)

          Text('选择文件查看详情')
            .fontSize(AppText.caption)
            .fontColor(AppColor.textTertiary)
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
      } else {
        Column() {
          // 上部：苹果 Finder 风格文件头 + 极简无硬框属性卡片
          Scroll() {
            Column({ space: AppSpace.md }) {
              Column({ space: 8 }) {
                Stack() {
                  SymbolGlyph(kindSymbol(this.item.hit.kind))
                    .fontSize(40)
                    .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                    .fontColor(kindSymbolColors(this.item.hit.kind))
                }
                .width(68)
                .height(68)
                .borderRadius(18)
                .backgroundColor(AppColor.select)

                Column({ space: 4 }) {
                  Text(this.item.hit.name)
                    .fontSize(AppText.body)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(AppColor.textPrimary)
                    .textAlign(TextAlign.Center)
                    .lineHeight(20)
                    .maxLines(3)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })

                  Text(this.subtitleOf(this.item))
                    .fontSize(AppText.micro)
                    .fontColor(AppColor.textTertiary)
                    .maxLines(1)
                }
                .width('100%')
                .alignItems(HorizontalAlign.Center)
              }
              .width('100%')
              .alignItems(HorizontalAlign.Center)
              .padding({ top: AppSpace.xs, bottom: AppSpace.xs })

              // 苹果 Finder 简介风格纯平属性列表（无灰底卡片嵌套，仅以发丝线自然分隔）
              // 注意：直接内联读取 this.item 及其 @Trace 属性，绝不使用按值传参的 @Builder，
              // 确保 ArkUI V2 在点击切换列表行或视口水合更新元数据时 100% 实时刷新。
              Column() {
                Row({ space: 8 }) {
                  Text('类型')
                    .fontSize(AppText.caption)
                    .fontColor(AppColor.textTertiary)
                    .flexShrink(0)
                  Text(this.extLabelOf(this.item))
                    .fontSize(AppText.caption)
                    .fontColor(AppColor.textPrimary)
                    .textAlign(TextAlign.End)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                }
                .width('100%')
                .padding({ top: 10, bottom: 10 })

                if ((this.item.hit.kind & KIND_FOLDER) === 0) {
                  Divider()
                    .strokeWidth(0.5)
                    .color(AppColor.divider)
                  Row({ space: 8 }) {
                    Text('大小')
                      .fontSize(AppText.caption)
                      .fontColor(AppColor.textTertiary)
                      .flexShrink(0)
                    Text(this.item.shownSize())
                      .fontSize(AppText.caption)
                      .fontColor(AppColor.textPrimary)
                      .textAlign(TextAlign.End)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)
                  }
                  .width('100%')
                  .padding({ top: 10, bottom: 10 })
                }

                Divider()
                  .strokeWidth(0.5)
                  .color(AppColor.divider)
                Row({ space: 8 }) {
                  Text('修改时间')
                    .fontSize(AppText.caption)
                    .fontColor(AppColor.textTertiary)
                    .flexShrink(0)
                  Text(this.item.shownMtime())
                    .fontSize(AppText.caption)
                    .fontColor(AppColor.textPrimary)
                    .textAlign(TextAlign.End)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                }
                .width('100%')
                .padding({ top: 10, bottom: 10 })

                Divider()
                  .strokeWidth(0.5)
                  .color(AppColor.divider)

                Column({ space: 6 }) {
                  Row() {
                    Text('位置')
                      .fontSize(AppText.caption)
                      .fontColor(AppColor.textTertiary)
                      .layoutWeight(1)
                    Row({ space: 3 }) {
                      SymbolGlyph($r('sys.symbol.doc_text_on_doc_text'))
                        .fontSize(11)
                        .fontColor([AppColor.textEmphasize])
                      Text('复制路径')
                        .fontSize(AppText.micro)
                        .fontColor(AppColor.textEmphasize)
                    }
                    .opacity(this.pathHovered ? 1 : 0)
                    .animation({ duration: 140, curve: Curve.EaseOut })
                    .hitTestBehavior(HitTestMode.None)
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Center)

                  Text(this.item.path)
                    .fontSize(11.5)
                    .fontColor(this.pathHovered ? AppColor.textEmphasize : AppColor.textSecondary)
                    .lineHeight(17)
                    .width('100%')
                    .maxLines(3)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .animation({ duration: 140, curve: Curve.EaseOut })
                    .onHover((isHover: boolean) => {
                      this.pathHovered = isHover;
                    })
                    .onClick(() => {
                      if (this.item !== null) {
                        this.handleCopyPath(this.item);
                      }
                    })
                }
                .width('100%')
                .padding({ top: 10, bottom: 10 })
              }
              .width('100%')
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }
          .align(Alignment.Top)
          .scrollBar(BarState.Off)
          .layoutWeight(1)

          // 下部：苹果 Finder 简介风格紧凑双主操作 + 单色轻盈工具键
          Column({ space: 6 }) {
            // 主/次操作并排：单行紧凑（32vp），把更多呼吸感留给上方文件信息
            Row({ space: 8 }) {
              Row({ space: 5 }) {
                SymbolGlyph(this.item.isFolder ? $r('sys.symbol.folder') : $r('sys.symbol.arrow_up_right'))
                  .fontSize(13)
                  .fontColor([AppColor.textOnBrand])
                Text(this.item.isFolder ? '打开文件夹' : '打开')
                  .fontSize(AppText.caption)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(AppColor.textOnBrand)
                  .maxLines(1)
              }
              .layoutWeight(1)
              .height(32)
              .borderRadius(9)
              .justifyContent(FlexAlign.Center)
              .backgroundColor(AppColor.brand)
              .hoverEffect(HoverEffect.Highlight)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              .onClick(() => {
                if (this.item !== null) {
                  this.handleOpen(this.item);
                }
              })

              if (!this.item.isFolder) {
                Row({ space: 5 }) {
                  SymbolGlyph($r('sys.symbol.eye'))
                    .fontSize(13)
                    .fontColor([AppColor.iconPrimary])
                  Text('预览')
                    .fontSize(AppText.caption)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(AppColor.textPrimary)
                    .maxLines(1)
                }
                .layoutWeight(1)
                .height(32)
                .borderRadius(9)
                .justifyContent(FlexAlign.Center)
                .backgroundColor(AppColor.rowSelected)
                .hoverEffect(HoverEffect.Highlight)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                .onClick(() => {
                  if (this.item !== null) {
                    this.handlePreview(this.item);
                  }
                })
              }
            }
            .width('100%')

            // 4 列单色无框轻盈工具键（复制 / 定位 / 分享 / 删除）
            Row({ space: 4 }) {
              Column({ space: 3 }) {
                SymbolGlyph($r('sys.symbol.doc_text_on_doc_text'))
                  .fontSize(15)
                  .fontColor([AppColor.iconPrimary])
                  .symbolEffect(new BounceSymbolEffect(EffectScope.WHOLE, EffectDirection.UP), this.copyBounce)
                Text('复制')
                  .fontSize(10.5)
                  .fontColor(AppColor.textSecondary)
              }
              .layoutWeight(1)
              .height(42)
              .borderRadius(8)
              .justifyContent(FlexAlign.Center)
              .accessibilityText('复制')
              .backgroundColor(Color.Transparent)
              .hoverEffect(HoverEffect.Highlight)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
              .onClick(() => {
                if (this.item !== null) {
                  this.handleCopyFile(this.item);
                }
              })

              Column({ space: 3 }) {
                SymbolGlyph($r('sys.symbol.folder'))
                  .fontSize(15)
                  .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                  .fontColor(['#D97706', '#F59E0B'])
                  .symbolEffect(new BounceSymbolEffect(EffectScope.WHOLE, EffectDirection.UP), this.locateBounce)
                Text('定位')
                  .fontSize(10.5)
                  .fontColor(AppColor.textSecondary)
              }
              .layoutWeight(1)
              .height(42)
              .borderRadius(8)
              .justifyContent(FlexAlign.Center)
              .accessibilityText('在文件管理器中定位')
              .backgroundColor(Color.Transparent)
              .hoverEffect(HoverEffect.Highlight)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
              .onClick(() => {
                if (this.item !== null) {
                  this.handleLocate(this.item);
                }
              })

              Column({ space: 3 }) {
                SymbolGlyph($r('sys.symbol.share'))
                  .fontSize(15)
                  .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                  .fontColor(['#0284C7', '#38BDF8'])
                  .symbolEffect(new BounceSymbolEffect(EffectScope.WHOLE, EffectDirection.UP), this.shareBounce)
                Text('分享')
                  .fontSize(10.5)
                  .fontColor(AppColor.textSecondary)
              }
              .layoutWeight(1)
              .height(42)
              .borderRadius(8)
              .justifyContent(FlexAlign.Center)
              .accessibilityText('分享文件')
              .backgroundColor(Color.Transparent)
              .hoverEffect(HoverEffect.Highlight)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
              .opacity(this.item.isFolder ? 0.38 : 1.0)
              .enabled(!this.item.isFolder)
              .onClick(() => {
                if (this.item !== null) {
                  this.handleShare(this.item);
                }
              })

              Column({ space: 3 }) {
                SymbolGlyph($r('sys.symbol.trash'))
                  .fontSize(15)
                  .fontColor([AppColor.danger])
                Text('删除')
                  .fontSize(10.5)
                  .fontColor(AppColor.danger)
              }
              .layoutWeight(1)
              .height(42)
              .borderRadius(8)
              .justifyContent(FlexAlign.Center)
              .accessibilityText('删除')
              .backgroundColor(Color.Transparent)
              .hoverEffect(HoverEffect.Highlight)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
              .onClick(() => {
                if (this.item !== null) {
                  this.onInteract();
                  this.onRequestDelete(this.item);
                }
              })
            }
            .width('100%')
          }
          .width('100%')
          .padding({ top: AppSpace.sm })
        }
        .width('100%')
        .height('100%')
      }
    }
    .width(this.paneWidth)
    .height('100%')
    .padding(AppSpace.lg)
    .backgroundColor(AppColor.surface)
    .border({ width: { left: 0.5 }, color: { left: AppColor.cardBorder } })
  }
}
