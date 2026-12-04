import { SearchHit } from 'libfilesearch.so';
import { HighlightSegment } from '../common/model/SearchModels';
import { formatSize } from '../common/util/FormatUtils';
import { buildHighlightSegments } from '../common/util/HighlightUtils';
import { SearchViewModel } from '../viewmodel/SearchViewModel';

@ComponentV2
export struct ResultList {
  /** V2 单向输入：组件内不持有、不修改 vm 本身，只读它的 @Trace 字段并调用其方法。 */
  @Require @Param vm: SearchViewModel;

  @Builder
  resultItem(hit: SearchHit): void {
    Row() {
      Column() {
        Text() {
          ForEach(buildHighlightSegments(hit.name, hit.ranges),
            (segment: HighlightSegment, idx: number) => {
              Span(segment.text)
                .fontColor(segment.highlight ? '#0A59F7' : '#182431')
                .fontWeight(segment.highlight ? FontWeight.Bold : FontWeight.Normal)
            },
            (segment: HighlightSegment, idx: number) => `${idx}_${segment.text}`)
        }
        .fontSize(15)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })

        Text(hit.path)
          .fontSize(12)
          .fontColor('#6B7785')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 4 })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Text(formatSize(hit.size))
        .fontSize(12)
        .fontColor('#8A9099')
        .margin({ left: 12 })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 10, bottom: 10 })
    .onClick(() => {
      // TODO V2：用 want + FileUri 关联系统应用打开文件
    })
  }

  build() {
    if (this.vm.resultCount === 0) {
      Column() {
        Text(this.vm.query.length === 0 ? '输入关键词开始搜索' : '没有找到匹配的文件')
          .fontSize(14)
          .fontColor('#8A9099')
      }
      .width('100%')
      .layoutWeight(1)
      .justifyContent(FlexAlign.Center)
    } else {
      List() {
        LazyForEach(this.vm.dataSource, (hit: SearchHit) => {
          ListItem() {
            this.resultItem(hit)
          }
        }, (hit: SearchHit) => `${hit.path}|${this.vm.query}|${this.vm.activeMask}`)
      }
      .width('100%')
      .layoutWeight(1)
      .divider({ strokeWidth: 0.5, color: '#E5E8EB' })
    }
  }
}
