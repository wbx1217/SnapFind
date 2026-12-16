import { SearchHit } from 'libfilesearch.so';
import { KIND_FOLDER } from '../common/constants/SearchKinds';
import { HighlightSegment } from '../common/model/SearchModels';
import { AppColor, AppRadius } from '../common/theme/AppTheme';
import { kindSymbol, kindSymbolColors } from '../common/util/FileKindIcon';
import { formatMtime, formatSize } from '../common/util/FormatUtils';
import { buildHighlightSegments } from '../common/util/HighlightUtils';

function parentDirOf(fullPath: string): string {
  const idx = fullPath.lastIndexOf('/');
  return idx > 0 ? fullPath.slice(0, idx) : '/';
}

/**
 * 快速搜索窗单列紧凑结果行（Raycast / Listary 范式，46vp 高）。
 *
 * 复用 FileKindIcon / HighlightUtils / FormatUtils 与 AppColor 中性玻璃选中态。
 */
@ComponentV2
export struct QuickResultRow {
  @Param @Require hit: SearchHit;
  @Param selected: boolean = false;
  @Event onHoverSelect: () => void = () => {};
  @Event onPrimaryOpen: () => void = () => {};
  @Event onOpenActions: () => void = () => {};
  @Local hovered: boolean = false;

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
          }, (seg: HighlightSegment, idx: number) => `${idx}_${seg.text}`)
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
      this.selected ? AppColor.rowSelected : (this.hovered ? AppColor.rowHover : Color.Transparent)
    )
    .border({
      width: this.selected ? 0.5 : 0,
      color: this.selected ? AppColor.cardBorder : Color.Transparent
    })
    .alignItems(VerticalAlign.Center)
    .onHover((isHover: boolean) => {
      this.hovered = isHover;
      if (isHover) {
        this.onHoverSelect();
      }
    })
    .onClick(() => {
      this.onPrimaryOpen();
    })
    .onMouse((event: MouseEvent) => {
      if (event.button === MouseButton.Right && event.action === MouseAction.Release) {
        this.onHoverSelect();
        this.onOpenActions();
      }
    })
  }
}
