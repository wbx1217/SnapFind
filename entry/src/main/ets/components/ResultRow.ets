import { common } from '@kit.AbilityKit';
import { KIND_FOLDER } from '../common/constants/SearchKinds';
import { HighlightSegment } from '../common/model/SearchModels';
import { AppColor, AppSize, AppSpace, AppText } from '../common/theme/AppTheme';
import { kindSymbol, kindSymbolColors } from '../common/util/FileKindIcon';
import { buildHighlightSegments } from '../common/util/HighlightUtils';
import { ResultItem } from '../data/model/ResultItem';
import { FileActionService } from '../data/service/FileActionService';
import { ResultContextMenu } from './ResultContextMenu';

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
  @Param hideDivider: boolean = false;
  @Param contextMenuFocused: boolean = false;
  @Param contextMenuDimmed: boolean = false;
  @Param rowIndex: number = 0;
  @Param animBatch: number = 0;
  @Param animBatchAt: number = 0;
  @Event onSelect: (ctrl: boolean, shift: boolean) => void = (_ctrl: boolean, _shift: boolean): void => {};
  @Event onHoverChanged: (hovered: boolean) => void = (): void => {};
  @Event onContextMenuOpen: (path: string) => void = (): void => {};
  @Event onContextMenuClose: (path: string) => void = (): void => {};
  @Event onRequestDelete: (item: ResultItem) => void = (_item: ResultItem): void => {};

  @Local hovered: boolean = false;
  @Local hoverScale: number = 1.0;
  @Local enterScale: number = 1;
  @Local enterOpacity: number = 1;
  @Local enterOffsetY: number = 0;
  private lastClickAt: number = 0;
  private animTimer: number = -1;
  private activeMenuPath: string = '';

  aboutToAppear(): void {
    // 仅在当前 animBatch 刚触发的短窗口内播放首屏错峰入场；
    // 后续后台增量刷新或滚动新挂入的行直接静默呈现，不打乱视觉节奏。
    if (this.animBatch > 0 && this.animBatchAt > 0 && Date.now() - this.animBatchAt <= 220) {
      this.playEntrance();
    }
  }

  aboutToDisappear(): void {
    if (this.animTimer >= 0) {
      clearTimeout(this.animTimer);
      this.animTimer = -1;
    }
    if (this.activeMenuPath.length > 0) {
      const closingPath: string = this.activeMenuPath;
      this.activeMenuPath = '';
      this.onContextMenuClose(closingPath);
    }
  }

  @Monitor('item', 'animBatch')
  onRowStateChanged(monitor: IMonitor): void {
    const itemChanged: boolean = monitor.value('item') !== undefined;
    const batchChanged: boolean = monitor.value('animBatch') !== undefined;
    if (itemChanged) {
      if (this.hovered) {
        this.hovered = false;
        this.hoverScale = 1.0;
        this.onHoverChanged(false);
      }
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
    // 通过按值传参快照菜单弹出时的目标项，防止动效窗口内后台扫描复用行节点导致误操作其他文件。
    this.rowContextMenuFor(this.item)
  }

  @Builder
  private rowContextMenuFor(target: ResultItem) {
    ResultContextMenu({
      isFolder: target.isFolder,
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
        this.contextMenuFocused || this.selected
          ? AppColor.rowSelected
          : (this.hovered ? AppColor.rowHover : Color.Transparent)
      )
      // 恒定 0.6vp 边框宽度（仅切颜色），彻底消除悬停/选中时内容向内收缩抖动
      .border({
        width: 0.6,
        color: this.contextMenuFocused || this.selected ? AppColor.glassBorder : Color.Transparent,
      })
      .shadow(this.contextMenuFocused ? {
        radius: 12,
        color: AppColor.sheetShadow,
        offsetY: 3,
      } : (this.selected ? {
        radius: 6,
        color: AppColor.cardShadow,
        offsetY: 1,
      } : {
        radius: 0,
        color: Color.Transparent,
        offsetY: 0,
      }))
      .scale(this.contextMenuFocused ? { x: 1.012, y: 1.012 } : { x: this.hoverScale, y: this.hoverScale })
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.988 })

      Divider()
        .width('100%')
        .strokeWidth(0.5)
        .color(AppColor.divider)
        .margin({ left: 52, right: AppSpace.md })
        .opacity(this.item.showDivider && !this.hideDivider ? 1 : 0)
        .animation({ duration: 90, curve: Curve.EaseOut })
    }
    .width('100%')
    .padding({ left: 8, right: 16 })
    .zIndex(this.contextMenuFocused || this.hovered ? 2 : (this.selected ? 1 : 0))
    .scale({ x: this.enterScale, y: this.enterScale })
    .opacity(this.enterOpacity * (this.contextMenuDimmed ? 0.48 : 1))
    .translate({ y: this.enterOffsetY })
    .onHover((isHover: boolean) => {
      this.onHoverChanged(isHover);
      this.hovered = isHover;
      // ArkUI animateTo 可随时打断：快速划过时直接从当前插值回弹到 1.0
      this.getUIContext().animateTo({
        duration: isHover ? 120 : 100,
        curve: Curve.EaseOut,
      }, () => {
        this.hoverScale = isHover ? 1.011 : 1.0;
      });
    })
    .onClick((event: ClickEvent) => {
      // 单击立刻选中联动预览（不与 TapGesture 竞争，零延迟）；按住 Ctrl/Shift 进入多选模式；320ms 内普通双击打开。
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
        // P2-21：右键目标一律先收敛为单选，再弹出菜单。此前在已多选行上右键会跳过 onSelect，
        // 导致菜单“删除/复制路径”只作用于目标项而多选高亮仍保留，菜单与界面语义不一致。
        // 统一收敛后：菜单动作、删除确认框目标与高亮选区始终是同一项。
        this.onSelect(false, false);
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
