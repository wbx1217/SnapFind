import { common } from '@kit.AbilityKit';
import { KIND_FOLDER } from '../common/constants/SearchKinds';
import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { kindSymbol, kindSymbolColors } from '../common/util/FileKindIcon';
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
  @Param paneWidth: number = 276;

  @Local openBounce: number = 0;
  @Local previewBounce: number = 0;
  @Local locateBounce: number = 0;
  @Local shareBounce: number = 0;
  @Local copied: boolean = false;
  private copyResetTimer: number = -1;

  @Monitor('selectedPath')
  onSelectionChanged(): void {
    // 切换文件时复位「已复制」状态，避免把上一个文件的复制态带过来。
    if (this.copied) {
      this.copied = false;
      if (this.copyResetTimer >= 0) {
        clearTimeout(this.copyResetTimer);
        this.copyResetTimer = -1;
      }
    }
  }

  aboutToDisappear(): void {
    if (this.copyResetTimer >= 0) {
      clearTimeout(this.copyResetTimer);
      this.copyResetTimer = -1;
    }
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
      return item.hit.name.slice(dot).toUpperCase();
    }
    return '文件';
  }

  private async handleOpen(item: ResultItem): Promise<void> {
    this.openBounce++;
    const isFolder: boolean = (item.hit.kind & KIND_FOLDER) !== 0;
    const ok: boolean = await FileActionService.openFile(this.hostContext(), item.path, isFolder);
    if (!ok) {
      this.showToast('未找到可打开此文件的应用');
    }
  }

  private async handlePreview(item: ResultItem): Promise<void> {
    if ((item.hit.kind & KIND_FOLDER) !== 0) {
      return;
    }
    this.previewBounce++;
    const ok: boolean = await FileActionService.previewFile(this.hostContext(), item.path, item.hit.name);
    if (!ok) {
      this.showToast('该文件类型暂不支持系统快速预览');
    }
  }

  private async handleLocate(item: ResultItem): Promise<void> {
    this.locateBounce++;
    const isFolder: boolean = (item.hit.kind & KIND_FOLDER) !== 0;
    const ok: boolean = await FileActionService.locateParent(this.hostContext(), item.path, isFolder);
    if (!ok) {
      this.showToast('打开所在目录失败');
    }
  }

  private async handleCopy(item: ResultItem): Promise<void> {
    const ok: boolean = await FileActionService.copyPath(item.path);
    if (!ok) {
      this.showToast('复制路径失败');
      return;
    }
    this.copied = true;
    if (this.copyResetTimer >= 0) {
      clearTimeout(this.copyResetTimer);
    }
    this.copyResetTimer = setTimeout((): void => {
      this.copied = false;
      this.copyResetTimer = -1;
    }, 1400) as number;
  }

  private async handleShare(item: ResultItem): Promise<void> {
    if ((item.hit.kind & KIND_FOLDER) !== 0) {
      this.showToast('暂不支持直接分享文件夹');
      return;
    }
    this.shareBounce++;
    const ok: boolean = await FileActionService.shareFile(this.hostContext(), item.path, item.hit.name);
    if (!ok) {
      this.showToast('拉起系统分享失败');
    }
  }

  build() {
    Column() {
      if (this.item === null) {
        Column({ space: AppSpace.sm }) {
          SymbolGlyph($r('sys.symbol.eye'))
            .fontSize(28)
            .fontColor([AppColor.iconSecondary])
          Text('选择任意文件查看详情')
            .fontSize(AppText.caption)
            .fontColor(AppColor.textTertiary)
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
      } else {
        Column() {
          // 上部：贴顶对齐的大图标 + 文件名 + 元数据（全屏不会漂移居中）
          Scroll() {
            Column({ space: AppSpace.md }) {
              Column({ space: AppSpace.sm }) {
                Stack() {
                  SymbolGlyph(kindSymbol(this.item.hit.kind))
                    .fontSize(42)
                    .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                    .fontColor(kindSymbolColors(this.item.hit.kind))
                }
                .width(74)
                .height(74)
                .borderRadius(20)
                .backgroundColor(Color.Transparent)
                .border({ width: 0.8, color: AppColor.cardBorder })

                Text(this.item.hit.name)
                  .fontSize(AppText.body)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(AppColor.textPrimary)
                  .textAlign(TextAlign.Center)
                  .maxLines(3)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })

                Text(this.extLabelOf(this.item))
                  .fontSize(11)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(AppColor.textEmphasize)
                  .padding({ left: 10, right: 10, top: 3, bottom: 3 })
                  .borderRadius(10)
                  .backgroundColor(AppColor.select)
              }
              .width('100%')
              .alignItems(HorizontalAlign.Center)
              .padding({ top: AppSpace.xs })

              Divider()
                .strokeWidth(0.5)
                .color(AppColor.cardBorder)

              // 信息卡片块
              Column({ space: AppSpace.sm }) {
                if ((this.item.hit.kind & KIND_FOLDER) === 0) {
                  Row() {
                    Text('大小')
                      .fontSize(AppText.caption)
                      .fontColor(AppColor.textTertiary)
                    Blank()
                    Text(this.item.shownSize())
                      .fontSize(AppText.caption)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(AppColor.textPrimary)
                  }
                  .width('100%')
                }

                Row() {
                  Text('修改时间')
                    .fontSize(AppText.caption)
                    .fontColor(AppColor.textTertiary)
                  Blank()
                  Text(this.item.shownMtime())
                    .fontSize(AppText.caption)
                    .fontColor(AppColor.textPrimary)
                }
                .width('100%')

                Column({ space: 4 }) {
                  Text('完整路径')
                    .fontSize(AppText.caption)
                    .fontColor(AppColor.textTertiary)
                    .width('100%')
                  Text(this.item.path)
                    .fontSize(11)
                    .fontColor(AppColor.textSecondary)
                    .width('100%')
                    .padding(10)
                    .borderRadius(10)
                    .backgroundColor(AppColor.subtleSurface)
                    .border({ width: 0.6, color: AppColor.cardBorder })
                    .maxLines(4)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .width('100%')
              }
              .width('100%')
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }
          .align(Alignment.Top)
          .scrollBar(BarState.Off)
          .layoutWeight(1)

          // 下部：三层 HDS 质感操作区
          Column({ space: 10 }) {
            // 第 1 层：主操作「打开文件」（柔和品牌蓝渐变 + 极轻投影 + 弹跳动效）
            Row({ space: 6 }) {
              SymbolGlyph($r('sys.symbol.arrow_up_right'))
                .fontSize(15)
                .fontColor([Color.White])
                .symbolEffect(new BounceSymbolEffect(EffectScope.WHOLE, EffectDirection.UP), this.openBounce)
              Text('打开文件')
                .fontSize(AppText.body)
                .fontWeight(FontWeight.Medium)
                .fontColor(Color.White)
            }
            .width('100%')
            .height(38)
            .borderRadius(19)
            .justifyContent(FlexAlign.Center)
            .linearGradient({
              direction: GradientDirection.Bottom,
              colors: [['#3B82F6', 0.0], ['#2563EB', 1.0]],
            })
            .shadow({ radius: 6, color: 'rgba(37, 99, 235, 0.12)', offsetY: 2 })
            .hoverEffect(HoverEffect.Highlight)
            .onClick(() => {
              if (this.item !== null) {
                this.handleOpen(this.item);
              }
            })

            // 第 2 层：次主操作「快速预览」（柔和轻边框 + 双色 eye + PreviewKit）
            Row() {
              Row({ space: 8 }) {
                SymbolGlyph($r('sys.symbol.eye'))
                  .fontSize(16)
                  .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                  .fontColor(['#3B82F6', '#93C5FD'])
                  .symbolEffect(new BounceSymbolEffect(EffectScope.WHOLE, EffectDirection.UP), this.previewBounce)
                Text('快速预览')
                  .fontSize(AppText.body)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(AppColor.textPrimary)
              }
              Blank()
              Text('Preview')
                .fontSize(10)
                .fontColor(AppColor.textTertiary)
                .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                .borderRadius(6)
                .backgroundColor(AppColor.surface)
                .border({ width: 0.5, color: AppColor.cardBorder })
            }
            .width('100%')
            .height(38)
            .padding({ left: 14, right: 12 })
            .borderRadius(19)
            .backgroundColor(AppColor.subtleSurface)
            .border({ width: 0.6, color: AppColor.cardBorder })
            .hoverEffect(HoverEffect.Highlight)
            .opacity((this.item.hit.kind & KIND_FOLDER) !== 0 ? 0.42 : 1.0)
            .enabled((this.item.hit.kind & KIND_FOLDER) === 0)
            .onClick(() => {
              if (this.item !== null) {
                this.handlePreview(this.item);
              }
            })

            // 第 3 层：3 列柔和语义多色 Symbol 辅助动作格（轻柔底色 + 细腻边框）
            Row({ space: 6 }) {
              // 位置
              Column({ space: 4 }) {
                SymbolGlyph($r('sys.symbol.folder'))
                  .fontSize(17)
                  .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                  .fontColor(['#E09F3E', '#F3C677'])
                  .symbolEffect(new BounceSymbolEffect(EffectScope.WHOLE, EffectDirection.UP), this.locateBounce)
                Text('位置')
                  .fontSize(11)
                  .fontColor(AppColor.textSecondary)
              }
              .layoutWeight(1)
              .padding({ top: 8, bottom: 8 })
              .borderRadius(AppRadius.card)
              .backgroundColor(AppColor.subtleSurface)
              .border({ width: 0.6, color: AppColor.cardBorder })
              .hoverEffect(HoverEffect.Highlight)
              .onClick(() => {
                if (this.item !== null) {
                  this.handleLocate(this.item);
                }
              })

              // 复制路径（ReplaceSymbolEffect 平滑切换为打勾）
              Column({ space: 4 }) {
                SymbolGlyph(this.copied ? $r('sys.symbol.checkmark') : $r('sys.symbol.doc_text_on_doc_text'))
                  .fontSize(17)
                  .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                  .fontColor(this.copied ? ['#22C55E'] : ['#3B82F6', '#93C5FD'])
                  .symbolEffect(new ReplaceSymbolEffect(EffectScope.WHOLE), this.copied ? 1 : 0)
                Text(this.copied ? '已复制' : '复制路径')
                  .fontSize(11)
                  .fontColor(this.copied ? '#22C55E' : AppColor.textSecondary)
              }
              .layoutWeight(1)
              .padding({ top: 8, bottom: 8 })
              .borderRadius(AppRadius.card)
              .backgroundColor(AppColor.subtleSurface)
              .border({ width: 0.6, color: AppColor.cardBorder })
              .hoverEffect(HoverEffect.Highlight)
              .onClick(() => {
                if (this.item !== null) {
                  this.handleCopy(this.item);
                }
              })

              // 分享（ShareKit）
              Column({ space: 4 }) {
                SymbolGlyph($r('sys.symbol.share'))
                  .fontSize(17)
                  .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
                  .fontColor(['#8B5CF6', '#C4B5FD'])
                  .symbolEffect(new BounceSymbolEffect(EffectScope.WHOLE, EffectDirection.UP), this.shareBounce)
                Text('分享')
                  .fontSize(11)
                  .fontColor(AppColor.textSecondary)
              }
              .layoutWeight(1)
              .padding({ top: 8, bottom: 8 })
              .borderRadius(AppRadius.card)
              .backgroundColor(AppColor.subtleSurface)
              .border({ width: 0.6, color: AppColor.cardBorder })
              .hoverEffect(HoverEffect.Highlight)
              .opacity((this.item.hit.kind & KIND_FOLDER) !== 0 ? 0.42 : 1.0)
              .onClick(() => {
                if (this.item !== null) {
                  this.handleShare(this.item);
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
    .borderRadius(16)
    .backgroundColor(AppColor.surface)
    .border({ width: 0.6, color: AppColor.cardBorder })
    .shadow({ radius: 6, color: AppColor.cardShadow, offsetY: 1 })
  }
}
