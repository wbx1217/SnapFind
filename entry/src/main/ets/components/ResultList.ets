import { SearchHit } from 'libfilesearch.so';
import { KIND_FOLDER } from '../common/constants/SearchKinds';
import { HighlightSegment } from '../common/model/SearchModels';
import { AppColor, AppRadius, AppSize, AppSpace, AppText } from '../common/theme/AppTheme';
import { kindSymbol } from '../common/util/FileKindIcon';
import { formatMtime, formatSize } from '../common/util/FormatUtils';
import { buildHighlightSegments } from '../common/util/HighlightUtils';
import { SearchViewModel } from '../viewmodel/SearchViewModel';

@ComponentV2
export struct ResultList {
  /** V2 单向输入：组件内不持有、不修改 vm 本身，只读它的 @Trace 字段并调用其方法。 */
  @Require @Param vm: SearchViewModel;
  /** 由首页传入的滚动器，标题栏靠它感知滚动（bindToScrollable）。 */
  @Require @Param listScroller: Scroller;
  /**
   * 头部浮层高度（搜索框 + 玻璃筛选条）。
   *
   * 用「透明 ListItem 占位」而不是 List 的 padding：
   * padding 区的滚动内容会被列表裁掉，玻璃条底下永远是纯色，材质等于白开。
   * 占位项会随列表一起滚走，后续行才能真正从玻璃下面穿过去。
   */
  @Require @Param topInset: number;

  /**
   * 结果行。
   *
   * 层次按 HDS 列表行的三段式：前置图标（类别）→ 主文本 + 次文本 → 尾部信息。
   * 前置图标固定 32 见方的弱底色块，让所有行的文本起点对齐、视觉重心一致；
   * 图标本身只用强制弱色（icon_secondary），不按类型上彩色——彩色图标堆在一起
   * 是界面显「俗」最快的办法。
   */
  @Builder
  resultItem(hit: SearchHit): void {
    Row({ space: AppSpace.md }) {
      Stack() {
        SymbolGlyph(kindSymbol(hit.kind))
          .fontSize(20)
          .fontColor([AppColor.iconSecondary])
      }
      .width(AppSize.iconHolder)
      .height(AppSize.iconHolder)
      .borderRadius(AppRadius.iconHolder)
      .backgroundColor(AppColor.fill)

      Column({ space: 2 }) {
        Text() {
          ForEach(buildHighlightSegments(hit.name, hit.ranges),
            (segment: HighlightSegment, idx: number) => {
              Span(segment.text)
                .fontColor(segment.highlight ? AppColor.textEmphasize : AppColor.textPrimary)
            },
            (segment: HighlightSegment, idx: number) => `${idx}_${segment.text}`)
        }
        .fontSize(AppText.body)
        .fontWeight(FontWeight.Medium)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })

        Text(hit.path)
          .fontSize(AppText.caption)
          .fontColor(AppColor.textSecondary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      // 右端元信息：大小 + 修改时间，两行右对齐。
      //
      // 目录不显示大小：Rust 侧 size 取的是 metadata.len()，目录拿到的是 inode 大小
      // （4 KB 这类值），对用户是纯误导。时间对目录同样有意义（目录内最后变更时间），保留。
      Column({ space: 2 }) {
        if ((hit.kind & KIND_FOLDER) === 0) {
          Text(formatSize(hit.size))
            .fontSize(AppText.caption)
            .fontColor(AppColor.textTertiary)
        }
        if (hit.mtime > 0) {
          Text(formatMtime(hit.mtime))
            .fontSize(AppText.caption)
            .fontColor(AppColor.textTertiary)
        }
      }
      .alignItems(HorizontalAlign.End)
      .margin({ left: AppSpace.sm })
    }
    .width('100%')
    .height(AppSize.row)
    .padding({ left: AppSize.gutter, right: AppSize.gutter })
    // 2in1 是鼠标主场景：没有悬停反馈，用户不知道鼠标停在哪一行。
    .hoverEffect(HoverEffect.Highlight)
    .onClick(() => {
      // TODO V2：用 want + FileUri 关联系统应用打开文件
    })
  }

  build() {
    if (this.vm.resultCount === 0) {
      // 空态不是一句灰字：给一个弱底圆形图标位 + 主文案 + 下一步提示，
      // 让「没结果」看起来是界面的一个状态，而不是页面没加载完。
      Column({ space: AppSpace.sm }) {
        Stack() {
          SymbolGlyph($r('sys.symbol.magnifyingglass'))
            .fontSize(26)
            .fontColor([AppColor.iconSecondary])
        }
        .width(64)
        .height(64)
        .borderRadius(32)
        .backgroundColor(AppColor.fill)

        Text(this.vm.query.length === 0 ? '输入关键词开始搜索' : '没有找到匹配的文件')
          .fontSize(AppText.section)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppColor.textPrimary)
          .margin({ top: AppSpace.xs })

        Text(this.vm.query.length === 0
          ? '只搜索已索引的目录，可在标题栏「目录」里调整范围'
          : '试试减少关键词，或把文件类型切回「全部」')
          .fontSize(AppText.caption)
          .fontColor(AppColor.textSecondary)
      }
      .width('100%')
      .height('100%')
      .padding({ top: this.topInset, left: AppSpace.xl, right: AppSpace.xl })
      .justifyContent(FlexAlign.Center)
    } else {
      List({ scroller: this.listScroller }) {
        // 头部让位项：滚动时它会滚出去，结果行随后从玻璃条底下穿过。
        ListItem() {
          Row().width('100%').height(this.topInset)
        }

        LazyForEach(this.vm.dataSource, (hit: SearchHit) => {
          ListItem() {
            this.resultItem(hit)
          }
        }, (hit: SearchHit) => `${hit.path}|${this.vm.query}|${this.vm.activeMask}`)
      }
      .width('100%')
      // Stack 里没有主轴，layoutWeight 不生效，必须显式撑满。
      .height('100%')
      // 分割线不横贯整行：左侧缩进到文本起点，和 HDS 列表的「线只连内容区」一致。
      .divider({
        strokeWidth: 0.5,
        color: AppColor.divider,
        startMargin: AppSize.gutter + AppSize.iconHolder + AppSpace.md,
        endMargin: AppSize.gutter,
      })
    }
  }
}
