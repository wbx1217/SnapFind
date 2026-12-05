import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ResultItem } from '../data/model/ResultItem';
import { LOG_DOMAIN, LOG_TAG } from '../common/constants/AppConfig';
import { AppColor, AppSpace, AppText } from '../common/theme/AppTheme';
import { SearchViewModel } from '../viewmodel/SearchViewModel';
import { ResultRow } from './ResultRow';

/**
 * 列表顶部与头部浮层之间留的呼吸位。
 *
 * 不留这一截，第一条结果的顶边和浮层底边严丝合缝：悬停时那圈内缩圆角块的上边
 * 直接贴住浮层，看着像第一行被压掉了一截。留白是让「第一行」看起来完整，
 * 不是给浮层让位——让位由 topInset 负责。
 */
const LIST_TOP_GAP: number = AppSpace.sm;

@ComponentV2
export struct ResultList {
  /** V2 单向输入：组件内不持有、不修改 vm 本身，只读它的 @Trace 字段并调用其方法。 */
  @Require @Param vm: SearchViewModel;
  /** 由首页传入的滚动器，标题栏靠它感知滚动（bindToScrollable）。 */
  @Require @Param listScroller: Scroller;
  /**
   * 头部浮层高度（搜索框 + 筛选条）。
   *
   * 用「透明 ListItem 占位」而不是 List 的 padding：
   * padding 区的滚动内容会被列表裁掉，滚过去的行会在 padding 边界上被切断，
   * 而不是从浮层底下穿过去。占位项会随列表一起滚走。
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
        // 头部让位项：滚动时它会滚出去，结果行随后从浮层底下穿过。
        ListItem() {
          Row().width('100%').height(this.topInset + LIST_TOP_GAP)
        }

        // 键值只取 path：它表达「这是哪一行」，不参与内容判断。
        // 高亮区间、分割线这些随搜索变化的内容由 ResultItem 的 @Trace 驱动刷新；
        // 把 query 拼进键值等于每次换筛选都整表重建、滚动位置丢失。
        LazyForEach(this.vm.dataSource, (item: ResultItem) => {
          ListItem() {
            // 分割线由行自己画（最后一行不画）。用 List 的 divider 时，
            // 它会在「让位项」和第一条结果之间也画一条，那条线正好落在浮层底边，
            // 看起来就是「第一行上面被横切了一刀」。
            ResultRow({ item: item })
          }
        }, (item: ResultItem) => item.path)
      }
      .width('100%')
      // Stack 里没有主轴，layoutWeight 不生效，必须显式撑满。
      .height('100%')
    }
  }
}
