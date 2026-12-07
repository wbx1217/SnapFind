import { common } from '@kit.AbilityKit';
import { KIND_FOLDER } from '../common/constants/SearchKinds';
import { HighlightSegment } from '../common/model/SearchModels';
import { AppColor, AppSize, AppSpace, AppText } from '../common/theme/AppTheme';
import { kindSymbol, kindSymbolColors } from '../common/util/FileKindIcon';
import { buildHighlightSegments } from '../common/util/HighlightUtils';
import { ResultItem } from '../data/model/ResultItem';
import { FileActionService } from '../data/service/FileActionService';

const HOVER_FADE_IN_MS: number = 80;
/** 仅对首屏视口内前 14 条应用错峰入场动效，超出首屏的滚动复用行零延迟，保证 120Hz 满帧滚动。 */
const STAGGER_VISIBLE_LIMIT: number = 14;
const STAGGER_STEP_MS: number = 18;
const STAGGER_DURATION_MS: number = 200;

/**
 * 单条搜索结果行：
 * - 多色语义 SymbolGlyph 图标；
 * - 单击选中并联动右侧快速预览栏，双击直接调用系统打开文件；
 * - 首屏视口结果支持逐条错峰缩放入场动效（仅在首次出结果或主动变更查询时触发）。
 */
@ComponentV2
export struct ResultRow {
  @Require @Param item: ResultItem;
  @Param selected: boolean = false;
  @Param rowIndex: number = 0;
  @Param animBatch: number = 0;
  @Event onSelect: () => void = (): void => {};

  @Local hovered: boolean = false;
  @Local enterScale: number = 1;
  @Local enterOpacity: number = 1;
  @Local enterOffsetY: number = 0;
  private lastClickAt: number = 0;
  private animTimer: number = -1;

  aboutToAppear(): void {
    this.playEntrance();
  }

  aboutToDisappear(): void {
    if (this.animTimer >= 0) {
      clearTimeout(this.animTimer);
      this.animTimer = -1;
    }
  }

  @Monitor('item', 'animBatch')
  onRowStateChanged(monitor: IMonitor): void {
    const itemChanged: boolean = monitor.value('item') !== undefined;
    const batchChanged: boolean = monitor.value('animBatch') !== undefined;
    if (itemChanged) {
      this.hovered = false;
      this.lastClickAt = 0;
    }
    if (batchChanged) {
      this.playEntrance();
      return;
    }
    // 仅 item 因虚拟滚动复用发生变化：无条件复位入场态，避免 delay 阶段残留 enterOpacity = 0。
    if (itemChanged) {
      if (this.animTimer >= 0) {
        clearTimeout(this.animTimer);
        this.animTimer = -1;
      }
      this.enterScale = 1;
      this.enterOpacity = 1;
      this.enterOffsetY = 0;
    }
  }

  private playEntrance(): void {
    if (this.animTimer >= 0) {
      clearTimeout(this.animTimer);
      this.animTimer = -1;
    }
    if (this.animBatch <= 0 || this.rowIndex < 0 || this.rowIndex >= STAGGER_VISIBLE_LIMIT) {
      this.enterScale = 1;
      this.enterOpacity = 1;
      this.enterOffsetY = 0;
      return;
    }
    // 先将起始态提交到当前帧，下一帧再发起 animateTo：
    // 否则跨分类复用旧节点时「1 → 0 → 1」会被 ArkUI 同帧状态合批吞掉，导致部分行无动效。
    this.enterScale = 0.94;
    this.enterOpacity = 0;
    this.enterOffsetY = 8;
    const delayMs: number = this.rowIndex * STAGGER_STEP_MS;
    this.animTimer = setTimeout((): void => {
      this.animTimer = -1;
      this.getUIContext().animateTo({
        duration: STAGGER_DURATION_MS,
        delay: delayMs,
        curve: Curve.EaseOut,
      }, () => {
        this.enterScale = 1;
        this.enterOpacity = 1;
        this.enterOffsetY = 0;
      });
    }, 16) as number;
  }

  private showToast(msg: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({
        message: msg,
        duration: 1600,
      });
    } catch (_err) {
      // ignore
    }
  }

  private async openNow(): Promise<void> {
    if (this.item.failed || !FileActionService.fileExists(this.item.path)) {
      this.showToast(this.item.isFolder ? '文件夹不存在，可能已被移动或删除' : '文件不存在，可能已被移动或删除');
      return;
    }
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.openFile(context, this.item.path, this.item.isFolder);
    if (!ok) {
      this.showToast(this.item.isFolder ? '打开文件夹失败' : '未找到可打开此文件的应用');
    }
  }

  private async previewNow(): Promise<void> {
    if (this.item.isFolder) {
      return;
    }
    if (this.item.failed || !FileActionService.fileExists(this.item.path)) {
      this.showToast('文件不存在，可能已被移动或删除');
      return;
    }
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.previewFile(context, this.item.path, this.item.hit.name);
    if (!ok) {
      this.showToast('该文件类型暂不支持系统快速预览');
    }
  }

  private async locateNow(): Promise<void> {
    if (this.item.failed || !FileActionService.fileExists(this.item.path)) {
      this.showToast(this.item.isFolder ? '文件夹不存在，可能已被移动或删除' : '文件不存在，可能已被移动或删除');
      return;
    }
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.locateParent(context, this.item.path, this.item.isFolder);
    if (!ok) {
      this.showToast('打开所在目录失败');
    }
  }

  private async copyPathNow(): Promise<void> {
    const ok: boolean = await FileActionService.copyPath(this.item.path);
    this.showToast(ok ? '已复制文件路径' : '复制路径失败');
  }

  private async shareNow(): Promise<void> {
    if (this.item.isFolder) {
      return;
    }
    if (this.item.failed || !FileActionService.fileExists(this.item.path)) {
      this.showToast('文件不存在，可能已被移动或删除');
      return;
    }
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.shareFile(context, this.item.path, this.item.hit.name);
    if (!ok) {
      this.showToast('拉起系统分享失败');
    }
  }

  @Builder
  private rowContextMenu() {
    Menu() {
      MenuItem({ content: this.item.isFolder ? '打开文件夹' : '打开文件' })
        .onClick(() => {
          this.openNow();
        })
      if (!this.item.isFolder) {
        MenuItem({ content: '快速预览' })
          .onClick(() => {
            this.previewNow();
          })
      }
      MenuItem({ content: '在文件管理器中定位' })
        .onClick(() => {
          this.locateNow();
        })
      MenuItem({ content: '复制文件路径' })
        .onClick(() => {
          this.copyPathNow();
        })
      if (!this.item.isFolder) {
        MenuItem({ content: '分享' })
          .onClick(() => {
            this.shareNow();
          })
      }
    }
  }

  build() {
    Column() {
      Row({ space: AppSpace.md }) {
        Stack() {
          SymbolGlyph(kindSymbol(this.item.hit.kind))
            .fontSize(25)
            .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
            .fontColor(kindSymbolColors(this.item.hit.kind))
        }
        .width(AppSize.iconHolder)
        .height(AppSize.iconHolder)

        Column({ space: 2 }) {
          Text() {
            ForEach(buildHighlightSegments(this.item.hit.name, this.item.ranges),
              (segment: HighlightSegment, idx: number) => {
                Span(segment.text)
                  .fontColor(segment.highlight ? AppColor.textEmphasize : AppColor.textPrimary)
                  .fontWeight(segment.highlight ? FontWeight.Bold : FontWeight.Medium)
              },
              (segment: HighlightSegment, idx: number) => `${idx}_${segment.highlight ? 1 : 0}_${segment.text}`)
          }
          .fontSize(AppText.body)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

          Text(this.item.parentDir)
            .fontSize(AppText.micro)
            .fontColor(AppColor.textTertiary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Column({ space: 2 }) {
          // 目录无大小，保留等高空白占位，使下方修改时间始终与普通文件行严格对齐
          Text(this.item.isFolder ? ' ' : this.item.shownSize())
            .fontSize(AppText.caption)
            .fontColor(AppColor.textSecondary)
          if (this.item.failed || this.item.hit.mtime > 0 || !this.item.verified) {
            Text(this.item.shownMtime())
              .fontSize(AppText.micro)
              .fontColor(AppColor.textTertiary)
          }
        }
        .alignItems(HorizontalAlign.End)
        .margin({ left: AppSpace.sm })
      }
      .width('100%')
      .height(54)
      .padding({ left: AppSpace.md, right: AppSpace.md })
      .borderRadius(10)
      .backgroundColor(
        this.selected
          ? AppColor.select
          : (this.hovered ? AppColor.hover : Color.Transparent)
      )
      .border({
        width: this.selected ? 0.6 : 0,
        color: this.selected ? AppColor.selectBorder : Color.Transparent,
      })

      if (this.item.showDivider && !this.selected) {
        Divider()
          .width('100%')
          .strokeWidth(0.5)
          .color(AppColor.divider)
          .margin({ left: 52, right: AppSpace.md })
      }
    }
    .width('100%')
    .padding({ left: 8, right: 16 })
    .scale({ x: this.enterScale, y: this.enterScale })
    .opacity(this.enterOpacity)
    .translate({ y: this.enterOffsetY })
    .onHover((isHover: boolean) => {
      if (!isHover) {
        this.hovered = false;
        return;
      }
      this.getUIContext().animateTo({
        duration: HOVER_FADE_IN_MS,
        curve: Curve.Sharp,
      }, () => {
        this.hovered = true;
      });
    })
    .onClick(() => {
      // 单击立刻选中联动预览（不与 TapGesture 竞争，零延迟）；320ms 内二次点击判定为双击打开。
      const now: number = Date.now();
      this.onSelect();
      if (now - this.lastClickAt <= 320) {
        this.lastClickAt = 0;
        this.openNow();
      } else {
        this.lastClickAt = now;
      }
    })
    .bindContextMenu(this.rowContextMenu(), ResponseType.RightClick, {
      aboutToAppear: () => {
        this.onSelect();
      },
    })
  }
}
