import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { ScanPhase } from '../common/model/ScanPhase';

/** pill 的高度与圆角：一条细长的胶囊，不抢列表的注意力。 */
const PILL_HEIGHT: number = 32;
const PILL_BOTTOM: number = 24;
/** 圆点尺寸。进行中带呼吸动画，完成后静止。 */
const DOT_SIZE: number = 8;

/**
 * 底部居中的扫描状态提示。
 *
 * 存在的理由：有缓存时冷启动会先显示上次的数据，用户有权知道自己看的是旧数据。
 * 但这条信息必须**轻**——它不阻塞任何操作，也不该让人以为应用还没准备好。
 * 所以做成一个悬浮的小胶囊，放底部居中：
 * - 放顶部会和筛选条、结果计数挤在一起；
 * - 放底部居中视觉重量最低，且不遮住列表首行。
 *
 * 文案只有三种，不显示百分比细节以外的技术信息：
 * - 首次建立索引：`正在建立索引 45%`
 * - 有缓存更新中：`显示的是上次的数据，正在更新 45%`
 * - 刚完成：`已是最新`
 */
@ComponentV2
export struct ScanStatusPill {
  @Require @Param phase: ScanPhase;
  @Require @Param progress: number;
  /** 当前排序是否依赖统计信息。依赖时多提示一句，让用户知道顺序可能微调。 */
  @Param metaDependent: boolean = false;

  /** 百分比只按档位显示，避免每 500ms 跳一次数字造成闪烁。 */
  private bucket(): number {
    if (this.progress >= 100) {
      return 100;
    }
    if (this.progress >= 75) {
      return 75;
    }
    if (this.progress >= 50) {
      return 50;
    }
    if (this.progress >= 25) {
      return 25;
    }
    return 0;
  }

  private label(): string {
    if (this.phase === ScanPhase.Updated) {
      return '已是最新';
    }
    if (this.phase === ScanPhase.Building) {
      return `正在建立索引 ${this.bucket()}%`;
    }
    // 排序依赖 size/mtime 时多说一句：此时的顺序依据可能还是旧值，
    // 后台校准完成后才会完全准确。按名称排序不需要这句——名字永远是准的。
    return this.metaDependent
      ? `显示的是上次的数据，正在更新 ${this.bucket()}%（排序可能微调）`
      : `显示的是上次的数据，正在更新 ${this.bucket()}%`;
  }

  build() {
    // Idle 时整块不渲染：列表底部不该留一块空白占位。
    if (this.phase !== ScanPhase.Idle) {
      Row({ space: AppSpace.xs }) {
        // 进行中画圆点，完成画对勾：一眼区分「还在忙」和「好了」。
        if (this.phase === ScanPhase.Updated) {
          SymbolGlyph($r('sys.symbol.checkmark'))
            .fontSize(12)
            .fontColor([AppColor.textSecondary])
        } else {
          Stack()
            .width(DOT_SIZE)
            .height(DOT_SIZE)
            .borderRadius(DOT_SIZE / 2)
            .backgroundColor(AppColor.brand)
        }

        Text(this.label())
          .fontSize(AppText.caption)
          .fontColor(AppColor.textSecondary)
          .maxLines(1)
      }
      .height(PILL_HEIGHT)
      .padding({ left: AppSpace.md, right: AppSpace.md })
      .borderRadius(AppRadius.pill)
      .backgroundColor(AppColor.fill)
      .margin({ bottom: PILL_BOTTOM })
      // 悬浮在列表之上但不接收触摸：拖动列表时穿过它照样能滚。
      .hitTestBehavior(HitTestMode.Transparent)
    }
  }
}
