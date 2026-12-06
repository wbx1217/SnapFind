import { ResultItem } from '../data/model/ResultItem';
import { KIND_FOLDER } from '../common/constants/SearchKinds';
import { HighlightSegment } from '../common/model/SearchModels';
import { AppColor, AppRadius, AppSize, AppSpace, AppText } from '../common/theme/AppTheme';
import { kindSymbol } from '../common/util/FileKindIcon';
import { buildHighlightSegments } from '../common/util/HighlightUtils';

/**
 * 悬停底色的淡入时长。
 *
 * 系统 hoverEffect 用的是平台默认过渡（时长不可控、离开还要淡出），
 * 60vp 的行上表现为「鼠标已经到下一行，上一行还亮着」——这就是不跟手的来源。
 * 自己做状态后进出分开定：进 80ms 有过渡、出 0ms 立即还原。
 * 离开如果也淡出，快速划过会同时亮好几行，看起来更像卡顿而不是动效。
 */
const HOVER_FADE_IN_MS: number = 80;
const HOVER_FADE_OUT_MS: number = 0;

/**
 * 一条搜索结果。
 *
 * 单独成组件只是为了把悬停状态关在这一行里：@Local 变化只重绘本组件，
 * 不会牵动列表或 ViewModel；写在 @Builder 里就没有这个作用域，
 * 只能退回系统的 hoverEffect（即上面的问题）。
 *
 * 入参是 ResultItem 而不是裸 SearchHit：它带着 @Trace，高亮区间变化时
 * 只重绘这一行，不需要换掉 Repeat 的 key（换 key 等于整表重建）。
 */
@ComponentV2
export struct ResultRow {
  @Require @Param item: ResultItem;

  @Local hovered: boolean = false;

  build() {
    Column() {
      // 悬停底：左右各内缩 8、圆角 12 的块。
      // 内缩后行内 padding 从 20 减到 12，图标左边缘仍落在 gutter 上，
      // 与搜索框、筛选条、分割线共用同一条左基准线。
      Row({ space: AppSpace.md }) {
        // 前置图标固定 32 见方的弱底色块，让所有行的文本起点对齐、视觉重心一致。
        // 图标只用强制弱色（icon_secondary），不按类型上彩色——彩色图标堆在一起
        // 是界面显「俗」最快的办法。
        Stack() {
          SymbolGlyph(kindSymbol(this.item.hit.kind))
            .fontSize(20)
            .fontColor([AppColor.iconSecondary])
        }
        .width(AppSize.iconHolder)
        .height(AppSize.iconHolder)
        .borderRadius(AppRadius.iconHolder)
        .backgroundColor(AppColor.fill)

        Column({ space: 2 }) {
          Text() {
            ForEach(buildHighlightSegments(this.item.hit.name, this.item.ranges),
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

          Text(this.item.hit.path)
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
          // 未确认的条目用 shownSize()/shownMtime()：它们会把「值还是 0 且未确认」
          // 渲染成 `--`，而不是「0 B」/「1970-01-01」——那是可见的错误数据。
          if ((this.item.hit.kind & KIND_FOLDER) === 0) {
            Text(this.item.shownSize())
              .fontSize(AppText.caption)
              .fontColor(AppColor.textTertiary)
          }
          // 未确认或 stat 失败时不隐藏：显示 `--` 比整列消失更像「马上就来」，
          // 且失败条目必须始终占位，不能因旧 mtime>0 又画出旧值。
          if (this.item.failed || this.item.hit.mtime > 0 || !this.item.verified) {
            Text(this.item.shownMtime())
              .fontSize(AppText.caption)
              .fontColor(AppColor.textTertiary)
          }
        }
        .alignItems(HorizontalAlign.End)
        .margin({ left: AppSpace.sm })
      }
      .width('100%')
      .height(AppSize.row)
      .padding({ left: AppSpace.md, right: AppSpace.md })
      .borderRadius(AppRadius.card)
      .backgroundColor(this.hovered ? AppColor.hover : Color.Transparent)

      // 分割线画在悬停块之外：画在块内时，线的两端会被块的圆角切掉，
      // 悬停的一瞬间会看到线穿过圆角。
      //
      // 缩进到 gutter 而不是「文字起点」：每行都有前置图标，
      // 线跳过图标会让一行看起来被切成两半（图标下面无线、文字下面有线）。
      //
      // 「是不是最后一行」不在这里判断：Repeat 里已有行的节点不会因为后面多了/少了行而重建，
      // 用 index 判断会留下一条悬空的线。标志由 ViewModel 维护。
      if (this.item.showDivider) {
        Divider()
          .width('100%')
          .strokeWidth(0.5)
          .color(AppColor.divider)
          .margin({ left: AppSize.gutter, right: AppSize.gutter })
      }
    }
    .width('100%')
    .margin({ left: AppSize.rowHoverInset, right: AppSize.rowHoverInset })
    // onHover 挂在整行（含分割线那一像素）上：只挂在内缩块上时，
    // 指针落到两行交界处会瞬间丢悬停，闪一下。
    .onHover((isHover: boolean) => {
      this.getUIContext().animateTo({
        duration: isHover ? HOVER_FADE_IN_MS : HOVER_FADE_OUT_MS,
        curve: Curve.Sharp,
      }, () => {
        this.hovered = isHover;
      });
    })
    .onClick(() => {
      // TODO V2：用 want + FileUri 关联系统应用打开文件
    })
  }
}
