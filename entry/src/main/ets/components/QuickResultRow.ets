import { SearchHit } from 'libfilesearch.so';
import { KIND_FOLDER } from '../common/constants/SearchKinds';
import { HighlightSegment } from '../common/model/SearchModels';
import { AppColor, AppRadius } from '../common/theme/AppTheme';
import { kindSymbol, kindSymbolColors } from '../common/util/FileKindIcon';
import { formatMtime, formatSize } from '../common/util/FormatUtils';
import { buildHighlightSegments } from '../common/util/HighlightUtils';
import { QuickLauncherCoordinator } from '../data/service/QuickLauncherCoordinator';
import { ResultContextMenu } from './ResultContextMenu';

function parentDirOf(fullPath: string): string {
  const idx = fullPath.lastIndexOf('/');
  return idx > 0 ? fullPath.slice(0, idx) : '/';
}

/**
 * 快速搜索窗单列紧凑结果行（Raycast / Listary 范式，46vp 高）。
 *
 * - 固定 0.6vp 透明/显色边框，彻底消除悬停或选中时的内容内缩抖动；
 * - 鼠标悬停采用可打断的微幅放大上浮（scale 1.014 + zIndex 提层），快速划过即刻平滑回弹；
 * - 右键复用 ResultContextMenu + 原生 bindContextMenu，严格跟随鼠标坐标弹出且支持直接右键切换目标项。
 */
@ComponentV2
export struct QuickResultRow {
  @Param @Require hit: SearchHit;
  @Param selected: boolean = false;
  @Event onHoverSelect: () => void = () => {};
  @Event onPrimaryOpen: () => void = () => {};
  @Event onContextAction: (target: SearchHit, actionKey: string) => void = () => {};
  @Local hovered: boolean = false;
  @Local hoverScale: number = 1.0;
  @Local contextMenuOpen: boolean = false;

  aboutToDisappear(): void {
    if (this.contextMenuOpen) {
      this.contextMenuOpen = false;
      QuickLauncherCoordinator.releaseDismiss();
    }
  }

  private metaHint(): string {
    const isFolder = (this.hit.kind & KIND_FOLDER) !== 0;
    if (!isFolder && this.hit.verified && !this.hit.failed) {
      const sz = formatSize(this.hit.size);
      if (sz.length > 0) {
        return sz;
      }
    }
    if (this.hit.mtime > 0) {
      return formatMtime(this.hit.mtime);
    }
    return isFolder ? '文件夹' : '';
  }

  @Builder
  private rowContextMenu() {
    this.rowContextMenuFor(this.hit)
  }

  @Builder
  private rowContextMenuFor(target: SearchHit) {
    ResultContextMenu({
      isFolder: (target.kind & KIND_FOLDER) !== 0,
      onOpen: () => this.onContextAction(target, 'open'),
      onPreview: () => this.onContextAction(target, 'preview'),
      onLocate: () => this.onContextAction(target, 'locate'),
      onCopyFile: () => this.onContextAction(target, 'copyFile'),
      onCopyPath: () => this.onContextAction(target, 'copyPath'),
      onShare: () => this.onContextAction(target, 'share'),
      onDelete: () => this.onContextAction(target, 'delete'),
    })
  }

  build() {
    Row({ space: 11 }) {
      SymbolGlyph(kindSymbol(this.hit.kind))
        .fontSize(19)
        .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
        .fontColor(kindSymbolColors(this.hit.kind))

      Column({ space: 2 }) {
        Text() {
          ForEach(buildHighlightSegments(this.hit.name, this.hit.ranges), (seg: HighlightSegment) => {
            Span(seg.text)
              .fontSize(13.5)
              .fontWeight(seg.highlight ? FontWeight.Bold : FontWeight.Medium)
              .fontColor(seg.highlight ? AppColor.textEmphasize : AppColor.textPrimary)
          }, (seg: HighlightSegment, idx: number) => `${idx}_${seg.highlight ? 1 : 0}_${seg.text}`)
        }
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })

        Text(parentDirOf(this.hit.path))
          .fontSize(11)
          .fontColor(AppColor.textSecondary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      if (this.metaHint().length > 0) {
        Text(this.metaHint())
          .fontSize(11)
          .fontColor(AppColor.textTertiary)
          .maxLines(1)
      }
    }
    .width('100%')
    .height(46)
    .padding({ left: 12, right: 12 })
    .borderRadius(AppRadius.field)
    .backgroundColor(
      this.contextMenuOpen || this.selected
        ? AppColor.rowSelected
        : (this.hovered ? AppColor.rowHover : Color.Transparent)
    )
    // 恒定 0.6vp 边框宽度（仅切换颜色），彻底杜绝悬停/选中时内容向内收缩抖动
    .border({
      width: 0.6,
      color: this.contextMenuOpen || this.selected ? AppColor.glassBorder : Color.Transparent
    })
    .zIndex(this.contextMenuOpen || this.hovered ? 2 : (this.selected ? 1 : 0))
    .scale({ x: this.hoverScale, y: this.hoverScale })
    .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.985 })
    .alignItems(VerticalAlign.Center)
    .onHover((isHover: boolean) => {
      this.hovered = isHover;
      if (isHover) {
        this.onHoverSelect();
      }
      // ArkUI animateTo 天然可打断：快速划过时从当前插值立即回弹至 1.0
      this.getUIContext().animateTo({
        duration: isHover ? 120 : 100,
        curve: Curve.EaseOut
      }, () => {
        this.hoverScale = isHover ? 1.014 : 1.0;
      });
    })
    .onClick(() => {
      this.onPrimaryOpen();
    })
    .bindContextMenu(this.rowContextMenu(), ResponseType.RightClick, {
      borderRadius: 12,
      aboutToAppear: () => {
        this.onHoverSelect();
        if (!this.contextMenuOpen) {
          this.contextMenuOpen = true;
          QuickLauncherCoordinator.holdDismiss();
        }
      },
      aboutToDisappear: () => {
        if (this.contextMenuOpen) {
          this.contextMenuOpen = false;
          QuickLauncherCoordinator.releaseDismiss();
        }
      }
    })
  }
}
