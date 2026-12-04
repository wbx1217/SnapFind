import { SearchHit } from 'libfilesearch.so';
import { HighlightSegment } from '../common/model/SearchModels';
import { AppColor, AppSpace, AppText } from '../common/theme/AppTheme';
import { formatSize } from '../common/util/FormatUtils';
import { buildHighlightSegments } from '../common/util/HighlightUtils';
import { SearchViewModel } from '../viewmodel/SearchViewModel';

@ComponentV2
export struct ResultList {
  /** V2 单向输入：组件内不持有、不修改 vm 本身，只读它的 @Trace 字段并调用其方法。 */
  @Require @Param vm: SearchViewModel;
  /** 由首页传入的滚动器，标题栏靠它感知滚动（bindToScrollable）。 */
  @Require @Param listScroller: Scroller;

  @Builder
  resultItem(hit: SearchHit): void {
    Row() {
      Column() {
        Text() {
          ForEach(buildHighlightSegments(hit.name, hit.ranges),
            (segment: HighlightSegment, idx: number) => {
              Span(segment.text)
                .fontColor(segment.highlight ? AppColor.textEmphasize : AppColor.textPrimary)
                .fontWeight(segment.highlight ? FontWeight.Medium : FontWeight.Normal)
            },
            (segment: HighlightSegment, idx: number) => `${idx}_${segment.text}`)
        }
        .fontSize(AppText.body)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })

        Text(hit.path)
          .fontSize(AppText.caption)
          .fontColor(AppColor.textSecondary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: AppSpace.xs })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Text(formatSize(hit.size))
        .fontSize(AppText.caption)
        .fontColor(AppColor.textTertiary)
        .margin({ left: AppSpace.md })
    }
    .width('100%')
    .padding({ left: AppSpace.xl, right: AppSpace.xl, top: AppSpace.md, bottom: AppSpace.md })
    // 2in1 是鼠标主场景：没有悬停反馈，用户不知道鼠标停在哪一行。
    .hoverEffect(HoverEffect.Highlight)
    .onClick(() => {
      // TODO V2：用 want + FileUri 关联系统应用打开文件
    })
  }

  build() {
    if (this.vm.resultCount === 0) {
      Column({ space: AppSpace.md }) {
        SymbolGlyph($r('sys.symbol.magnifyingglass'))
          .fontSize(28)
          .fontColor([AppColor.iconSecondary])
        Text(this.vm.query.length === 0 ? '输入关键词开始搜索' : '没有找到匹配的文件')
          .fontSize(AppText.body)
          .fontColor(AppColor.textSecondary)
      }
      .width('100%')
      .layoutWeight(1)
      .justifyContent(FlexAlign.Center)
    } else {
      List({ scroller: this.listScroller }) {
        LazyForEach(this.vm.dataSource, (hit: SearchHit) => {
          ListItem() {
            this.resultItem(hit)
          }
        }, (hit: SearchHit) => `${hit.path}|${this.vm.query}|${this.vm.activeMask}`)
      }
      .width('100%')
      .layoutWeight(1)
      .divider({ strokeWidth: 0.5, color: AppColor.divider })
    }
  }
}
