import { common } from '@kit.AbilityKit';
import { KIND_FOLDER } from '../common/constants/SearchKinds';
import { AppColor, AppSpace, AppText } from '../common/theme/AppTheme';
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
  @Event onInteract: () => void = (): void => {};

  @Local locateBounce: number = 0;
  @Local shareBounce: number = 0;
  @Local copied: boolean = false;
  private copyResetTimer: number = -1;
  private disposed: boolean = false;
  private sharing: boolean = false;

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
    this.disposed = true;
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

  private async handleCopy(item: ResultItem): Promise<void> {
    this.onInteract();
    const targetPath: string = item.path;
    const ok: boolean = await FileActionService.copyPath(targetPath);
    if (this.disposed) {
      return;
    }
    if (!ok) {
      this.showToast('复制路径失败');
      return;
    }
    if (this.selectedPath !== targetPath) {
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
                .backgroundColor(AppColor.subtleSurface)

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
                  .fontColor(AppColor.textSecondary)
                  .padding({ left: 10, right: 10, top: 3, bottom: 3 })
                  .borderRadius(10)
                  .backgroundColor(AppColor.rowSelected)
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

          // 下部：两层轻盈操作区（第 1 行：打开文件 3 + 快速预览 2；第 2 行：位置 / 复制路径 / 分享 纯图标）
          Column({ space: 8 }) {
            Row({ space: 8 }) {
              // 主操作「打开文件 / 打开文件夹」（干净纯平系统品牌色，去渐变去阴影，与全应用极简语言统一）
              Row() {
                Text(this.item.isFolder ? '打开文件夹' : '打开文件')
                  .fontSize(AppText.body)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(AppColor.textOnBrand)
                  .maxLines(1)
              }
              .layoutWeight(3)
              .height(36)
              .borderRadius(10)
              .justifyContent(FlexAlign.Center)
              .backgroundColor(AppColor.brand)
              .hoverEffect(HoverEffect.Highlight)
              .stateStyles({
                pressed: {
                  .opacity(0.86)
                },
              })
              .onClick(() => {
                if (this.item !== null) {
                  this.handleOpen(this.item);
                }
              })

              // 次主操作「预览」（鸿蒙通透中性玻璃材质 + 主色加粗字，与主按钮拉开清晰主次层级）
              Row() {
                Text('预览')
                  .fontSize(AppText.body)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(AppColor.textPrimary)
                  .maxLines(1)
              }
              .layoutWeight(2)
              .height(36)
              .borderRadius(10)
              .justifyContent(FlexAlign.Center)
              .backgroundColor(AppColor.rowSelected)
              .border({ width: 0.6, color: AppColor.glassBorder })
              .hoverEffect(HoverEffect.Highlight)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              .stateStyles({
                pressed: {
                  .opacity(0.82)
                },
              })
              .opacity(this.item.isFolder ? 0.42 : 1.0)
              .enabled(!this.item.isFolder)
              .onClick(() => {
                if (this.item !== null) {
                  this.handlePreview(this.item);
                }
              })
            }
            .width('100%')

            // 第 2 层：3 列极简单色工具图标键（统一轻浅底 + 0.6vp 细腻微边框 + 标准线宽单色图标）
            Row({ space: 8 }) {
              // 位置（文件管理器定位）
              Stack() {
                SymbolGlyph($r('sys.symbol.folder'))
                  .fontSize(18)
                  .fontColor([AppColor.iconPrimary])
                  .symbolEffect(new BounceSymbolEffect(EffectScope.WHOLE, EffectDirection.UP), this.locateBounce)
              }
              .layoutWeight(1)
              .height(36)
              .borderRadius(10)
              .accessibilityText('在文件管理器中定位')
              .backgroundColor(AppColor.subtleSurface)
              .border({ width: 0.6, color: AppColor.cardBorder })
              .hoverEffect(HoverEffect.Highlight)
              .stateStyles({
                pressed: {
                  .backgroundColor(AppColor.fill)
                },
              })
              .onClick(() => {
                if (this.item !== null) {
                  this.handleLocate(this.item);
                }
              })

              // 复制路径（复制成功后短暂切换为绿色打勾反馈）
              Stack() {
                SymbolGlyph(this.copied ? $r('sys.symbol.checkmark') : $r('sys.symbol.doc_text_on_doc_text'))
                  .fontSize(18)
                  .fontColor([this.copied ? AppColor.success : AppColor.iconPrimary])
                  .symbolEffect(new ReplaceSymbolEffect(EffectScope.WHOLE), this.copied ? 1 : 0)
              }
              .layoutWeight(1)
              .height(36)
              .borderRadius(10)
              .accessibilityText('复制文件路径')
              .backgroundColor(AppColor.subtleSurface)
              .border({ width: 0.6, color: AppColor.cardBorder })
              .hoverEffect(HoverEffect.Highlight)
              .stateStyles({
                pressed: {
                  .backgroundColor(AppColor.fill)
                },
              })
              .onClick(() => {
                if (this.item !== null) {
                  this.handleCopy(this.item);
                }
              })

              // 分享（ShareKit + 同步碰一碰）
              Stack() {
                SymbolGlyph($r('sys.symbol.share'))
                  .fontSize(18)
                  .fontColor([AppColor.iconPrimary])
                  .symbolEffect(new BounceSymbolEffect(EffectScope.WHOLE, EffectDirection.UP), this.shareBounce)
              }
              .layoutWeight(1)
              .height(36)
              .borderRadius(10)
              .accessibilityText('分享文件')
              .backgroundColor(AppColor.subtleSurface)
              .border({ width: 0.6, color: AppColor.cardBorder })
              .hoverEffect(HoverEffect.Highlight)
              .stateStyles({
                pressed: {
                  .backgroundColor(AppColor.fill)
                },
              })
              .opacity(this.item.isFolder ? 0.42 : 1.0)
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
