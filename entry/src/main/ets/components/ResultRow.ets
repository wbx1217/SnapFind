import { common } from '@kit.AbilityKit';
import { HighlightSegment } from '../common/model/SearchModels';
import { AppColor, AppSpace, AppText } from '../common/theme/AppTheme';
import { kindSymbol, kindSymbolColors } from '../common/util/FileKindIcon';
import { buildHighlightSegments } from '../common/util/HighlightUtils';
import { ResultItem } from '../data/model/ResultItem';
import { FileActionService } from '../data/service/FileActionService';
import { ResultContextMenu } from './ResultContextMenu';

/**
 * 桌面级单条搜索结果行（macOS Finder / Linear 风格）：
 * - 严格两档色阶：主文件名 `textPrimary`（13.5vp），路径 / 大小 / 修改日期统一 `textSecondary`（12vp），彻底消除发虚与深浅割裂；
 * - 零缩放、零投影、零弹跳、零错峰入场延迟：搜索直出，悬浮极轻中性圆角底，选中清晰品牌柔和底，稳重利落；
 * - 右侧固定列宽（大小 76vp + 修改日期 116vp），与列表顶部轻表头逐像素对齐。
 */
@ComponentV2
export struct ResultRow {
  @Require @Param item: ResultItem;
  @Param selected: boolean = false;
  @Param hideDivider: boolean = false;
  @Param contextMenuFocused: boolean = false;
  @Param contextMenuDimmed: boolean = false;
  @Param rowIndex: number = 0;
  @Param animBatch: number = 0;
  @Param animBatchAt: number = 0;
  /** 当前列表多选集合：仅当本行已选中且 > 1 项时，右键按值快照该集合弹出批量菜单，防后台刷新串行误操作。 */
  @Param batchItems: ResultItem[] = [];
  @Event onSelect: (ctrl: boolean, shift: boolean) => void = (_ctrl: boolean, _shift: boolean): void => {};
  @Event onHoverChanged: (hovered: boolean) => void = (): void => {};
  @Event onContextMenuOpen: (path: string) => void = (): void => {};
  @Event onContextMenuClose: (path: string) => void = (): void => {};
  @Event onRequestDelete: (item: ResultItem) => void = (_item: ResultItem): void => {};
  @Event onBatchCopy: (items: ResultItem[]) => void = (_items: ResultItem[]): void => {};
  @Event onBatchDelete: (items: ResultItem[]) => void = (_items: ResultItem[]): void => {};

  @Local hovered: boolean = false;
  private lastClickAt: number = 0;
  private activeMenuPath: string = '';

  aboutToDisappear(): void {
    if (this.activeMenuPath.length > 0) {
      const closingPath: string = this.activeMenuPath;
      this.activeMenuPath = '';
      this.onContextMenuClose(closingPath);
    }
  }

  @Monitor('item')
  onItemChanged(): void {
    if (this.hovered) {
      this.hovered = false;
      this.onHoverChanged(false);
    }
    this.lastClickAt = 0;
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

  private async openNow(target: ResultItem = this.item): Promise<void> {
    if (target.failed || !FileActionService.fileExists(target.path)) {
      this.showToast(target.isFolder ? '文件夹不存在，可能已被移动或删除' : '文件不存在，可能已被移动或删除');
      return;
    }
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.openFile(context, target.path, target.isFolder);
    if (!ok) {
      this.showToast(target.isFolder ? '打开文件夹失败' : '未找到可打开此文件的应用');
    }
  }

  private async previewNow(target: ResultItem = this.item): Promise<void> {
    if (target.isFolder) {
      return;
    }
    if (target.failed || !FileActionService.fileExists(target.path)) {
      this.showToast('文件不存在，可能已被移动或删除');
      return;
    }
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.previewFile(context, target.path, target.hit.name);
    if (!ok) {
      this.showToast('该文件类型暂不支持系统快速预览');
    }
  }

  private async locateNow(target: ResultItem = this.item): Promise<void> {
    if (target.failed || !FileActionService.fileExists(target.path)) {
      this.showToast(target.isFolder ? '文件夹不存在，可能已被移动或删除' : '文件不存在，可能已被移动或删除');
      return;
    }
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.locateParent(context, target.path, target.isFolder);
    if (!ok) {
      this.showToast('打开所在目录失败');
    }
  }

  private async copyFileNow(target: ResultItem = this.item): Promise<void> {
    const msg: string = await FileActionService.copyFileWithMessage(target.path, target.isFolder, target.failed);
    this.showToast(msg);
  }

  private async copyPathNow(target: ResultItem = this.item): Promise<void> {
    const ok: boolean = await FileActionService.copyPath(target.path);
    this.showToast(ok ? '已复制文件路径' : '复制路径失败');
  }

  private async shareNow(target: ResultItem = this.item): Promise<void> {
    if (target.isFolder) {
      return;
    }
    if (target.failed || !FileActionService.fileExists(target.path)) {
      this.showToast('文件不存在，可能已被移动或删除');
      return;
    }
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.shareFile(context, target.path, target.hit.name);
    if (!ok) {
      this.showToast('拉起系统分享失败');
    }
  }

  @Builder
  private rowContextMenu() {
    // 通过按值传参快照菜单弹出时的目标项与批量集合，防止后台扫描/水合修改列表导致误操作其他文件。
    this.rowContextMenuFor(
      this.item,
      this.selected && this.batchItems.length > 1 ? this.batchItems.slice() : []
    )
  }

  @Builder
  private rowContextMenuFor(target: ResultItem, batchSnapshot: ResultItem[]) {
    ResultContextMenu({
      isFolder: target.isFolder,
      batchCount: batchSnapshot.length,
      onOpen: () => {
        this.openNow(target);
      },
      onPreview: () => {
        this.previewNow(target);
      },
      onLocate: () => {
        this.locateNow(target);
      },
      onCopyFile: () => {
        this.copyFileNow(target);
      },
      onCopyPath: () => {
        this.copyPathNow(target);
      },
      onShare: () => {
        this.shareNow(target);
      },
      onDelete: () => {
        this.onRequestDelete(target);
      },
      onBatchCopy: () => {
        if (batchSnapshot.length > 0) {
          this.onBatchCopy(batchSnapshot);
        }
      },
      onBatchDelete: () => {
        if (batchSnapshot.length > 0) {
          this.onBatchDelete(batchSnapshot);
        }
      },
    })
  }

  /** 拖拽浮窗：通透毛玻璃胶囊（多色文件图标 + 文件名），与全应用设计语言统一。 */
  @Builder
  private buildDragPill(target: ResultItem) {
    Row({ space: 8 }) {
      SymbolGlyph(kindSymbol(target.hit.kind))
        .fontSize(18)
        .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
        .fontColor(kindSymbolColors(target.hit.kind))
      Text(target.hit.name)
        .fontSize(AppText.caption)
        .fontWeight(FontWeight.Medium)
        .fontColor(AppColor.textPrimary)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .constraintSize({ maxWidth: 220 })
    }
    .height(36)
    .padding({ left: 12, right: 14 })
    .borderRadius(18)
    .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK, {
      policy: BlurStyleActivePolicy.ALWAYS_ACTIVE,
    })
    .border({ width: 0.6, color: AppColor.glassBorder })
    .shadow({ radius: 16, color: AppColor.sheetShadow, offsetY: 4 })
  }

  private isActive(): boolean {
    return this.contextMenuFocused || this.selected;
  }

  build() {
    Row() {
      Row({ space: 10 }) {
        Stack() {
          SymbolGlyph(kindSymbol(this.item.hit.kind))
            .fontSize(21)
            .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
            .fontColor(kindSymbolColors(this.item.hit.kind))
        }
        .width(26)
        .height(26)
        .flexShrink(0)

        Column({ space: 2 }) {
          Text() {
            ForEach(buildHighlightSegments(this.item.hit.name, this.item.ranges),
              (segment: HighlightSegment, idx: number) => {
                Span(segment.text)
                  .fontColor(segment.highlight ? AppColor.textEmphasize : AppColor.textPrimary)
                  .fontWeight(segment.highlight ? FontWeight.Bold : (this.isActive() ? FontWeight.Medium : FontWeight.Regular))
              },
              (segment: HighlightSegment, idx: number) => `${idx}_${segment.highlight ? 1 : 0}_${segment.text}`)
          }
          .fontSize(13.5)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

          Text(this.item.parentDir)
            .fontSize(AppText.caption)
            .fontColor(AppColor.textSecondary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        // Everything 紧凑双列：大小（78vp 右对齐）紧贴修改日期（104vp 左对齐），与放大后的表头精确对齐
        Row({ space: 0 }) {
          Text(this.item.isFolder ? '—' : this.item.shownSize())
            .width(78)
            .padding({ left: 4, right: 10 })
            .textAlign(TextAlign.End)
            .fontSize(AppText.caption)
            .fontColor(AppColor.textSecondary)
            .maxLines(1)

          Text(this.item.failed || this.item.hit.mtime > 0 || !this.item.verified ? this.item.shownMtime() : '—')
            .width(104)
            .padding({ left: 10, right: 2 })
            .textAlign(TextAlign.Start)
            .fontSize(AppText.caption)
            .fontColor(AppColor.textSecondary)
            .maxLines(1)
        }
        .alignItems(VerticalAlign.Center)
        .flexShrink(0)
        .margin({ left: AppSpace.sm })
      }
      .width('100%')
      .height(46)
      .padding({ left: AppSpace.md, right: 4 })
      .borderRadius(8)
      .backgroundColor(
        this.isActive()
          ? AppColor.select
          : (this.hovered ? AppColor.rowHover : Color.Transparent)
      )
      .animation({ duration: 80, curve: Curve.EaseOut })
    }
    .width('100%')
    .padding({ left: 8, right: 8, top: 1, bottom: 1 })
    .opacity(this.contextMenuDimmed ? 0.55 : 1)
    .onHover((isHover: boolean) => {
      this.hovered = isHover;
      this.onHoverChanged(isHover);
    })
    .onClick((event: ClickEvent) => {
      // 单击立刻选中联动预览；按住 Ctrl/Shift 进入多选模式；320ms 内普通双击打开。
      let ctrl: boolean = false;
      let shift: boolean = false;
      try {
        if (event.getModifierKeyState !== undefined) {
          ctrl = event.getModifierKeyState(['Ctrl']);
          shift = event.getModifierKeyState(['Shift']);
        }
      } catch (_err) {
        // ignore
      }
      this.onSelect(ctrl, shift);
      if (ctrl || shift) {
        this.lastClickAt = 0;
        return;
      }
      const now: number = Date.now();
      if (now - this.lastClickAt <= 320) {
        this.lastClickAt = 0;
        this.openNow();
      } else {
        this.lastClickAt = now;
      }
    })
    .draggable(!this.item.failed)
    .onDragStart((event: DragEvent): CustomBuilder | undefined => {
      const target: ResultItem = this.item;
      if (target.failed || !FileActionService.fileExists(target.path)) {
        return undefined;
      }
      const data = FileActionService.buildFileUnifiedData(target.path, target.isFolder);
      if (data === null) {
        return undefined;
      }
      event.setData(data);
      event.dragBehavior = DragBehavior.COPY;
      return (): void => {
        this.buildDragPill(target);
      };
    })
    .bindContextMenu(this.rowContextMenu(), ResponseType.RightClick, {
      borderRadius: 12,
      aboutToAppear: () => {
        this.activeMenuPath = this.item.path;
        // 若当前处于多选态且右键命中已选行，保留多选集合；右键未选行则折叠为单选（对齐 Finder/Explorer）。
        if (!(this.selected && this.batchItems.length > 1)) {
          this.onSelect(false, false);
        }
        this.onContextMenuOpen(this.activeMenuPath);
      },
      aboutToDisappear: () => {
        const closingPath: string = this.activeMenuPath;
        this.activeMenuPath = '';
        if (closingPath.length > 0) {
          this.onContextMenuClose(closingPath);
        }
      },
    })
  }
}
