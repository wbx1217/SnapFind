import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ResultItem } from '../data/model/ResultItem';
import { LOG_DOMAIN, LOG_TAG } from '../common/constants/AppConfig';
import { AppColor, AppSpace, AppText } from '../common/theme/AppTheme';
import { SearchViewModel } from '../viewmodel/SearchViewModel';
import { ResultRow } from './ResultRow';

/**
 * 列表顶部与头部之间留的呼吸位。
 *
 * 悬停块自带 12vp 圆角，间距必须大于圆角才看得见上沿：
 * 之前是 8vp，实测首行顶边距筛选条只有 13px（约 7vp），
 * 圆角上沿被压成一条直线，看起来就是「第一行没有上圆角」。
 */
const LIST_TOP_GAP: number = AppSpace.lg;

/**
 * 首帧主动水合时猜测的可见行数。
 *
 * onScrollIndex 要等第一次滚动才回调，若不在 onAppear 补一次，
 * 开局头几行会一直显示旧值或「--」。按最大化窗口实测 15.5 行取 16，
 * 多补几行只会多花几毫秒（每条 136µs），不会浪费到影响帧率。
 */
const VISIBLE_GUESS: number = 16;

@ComponentV2
export struct ResultList {
  /** V2 单向输入：组件内不持有、不修改 vm 本身，只读它的 @Trace 字段并调用其方法。 */
  @Require @Param vm: SearchViewModel;
  /** 由首页传入的滚动器，标题栏靠它感知滚动（bindToScrollable）。 */
  @Require @Param listScroller: Scroller;
  /**
   * 头部（搜索区 + 筛选条）总高。
   *
   * 用 List 的 contentStartOffset 让出这一截，不再塞一个透明 ListItem 占位：
   * Repeat 的使用限制明确「滚动容器内不建议同时包含 ListItem 与 Repeat」，
   * 而占位项还会让 onDataAdd 的下标整体偏移一格（上一轮专门验证过没出事，
   * 但那是运气，不是契约）。
   */
  @Require @Param topInset: number;
  /**
   * 「回顶」信号：由 ViewModel 在用户主动改搜索条件时 +1。
   *
   * 这里只负责执行，不判断该不该回顶——那是业务判断，属于 ViewModel。
   */
  @Param scrollResetToken: number = 0;

  @Monitor('scrollResetToken')
  onScrollReset(): void {
    try {
      this.listScroller.scrollToIndex(0);
    } catch (err) {
      // 空态切到有结果的那一帧，List 可能还没挂上滚动器；此时本来就在顶部，忽略即可。
      const e = err as BusinessError;
      hilog.debug(LOG_DOMAIN, LOG_TAG, `scroll reset skipped: ${e.code}`);
    }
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
        // 键值只取 path：它表达「这是哪一行」，不表达「画什么」。
        // 高亮区间、分割线由 ResultItem 的 @Trace 驱动，换筛选不再整表重建。
        Repeat<ResultItem>(this.vm.hits)
          .each((ri: RepeatItem<ResultItem>) => {
            ListItem() {
              // 分割线由行自己画（最后一行不画）。用 List 的 divider 时，
              // 它会在首行上方也画一条，正好压在筛选条底边上。
              ResultRow({ item: ri.item })
            }
          })
          .key((item: ResultItem): string => item.path)
          // 懒加载模式：按可视区域 + 预加载区域建节点，300 条不会一次性全建。
          // 不传参时 totalCount 取数组长度、reusable 默认 true。
          // 「只建可视行」由框架负责，不需要我们按 50 条切片：切片只会把一次
          // 亚毫秒的跨语言传输拆成四次，反而更慢。
          .virtualScroll()
      }
      .width('100%')
      // Stack 里没有主轴，layoutWeight 不生效，必须显式撑满。
      .height('100%')
      // 头部让位：内容区从筛选条下方开始，滚动时不会跑到头部浮层上面。
      .contentStartOffset(this.topInset + LIST_TOP_GAP)
      // 结果按 mtime 倒序，扫描期新文件会插到列表前部。没有这条属性，
      // 用户滚到中段时会被新插入的行顶下去；有了它，显示区域之前的增删
      // 保持视口不动（API 20）。
      .maintainVisibleContentPosition(true)
      // 视口水合：滑到哪一行，就把那一行附近的 size/mtime 补成真值。
      // 只更新值、不重排、不回顶 —— 滚动时列表不该自己动。
      .onScrollIndex((start: number, end: number) => {
        this.vm.hydrateVisible(start, end);
      })
      // 首帧不会触发 onScrollIndex，这里主动补一次，避免开局几行一直是旧值/占位。
      .onAppear(() => {
        this.vm.hydrateVisible(0, VISIBLE_GUESS);
      })
    }
  }
}
