import { AppColor, AppSize, AppSpace, AppText } from '../common/theme/AppTheme';
import { SearchViewModel } from '../viewmodel/SearchViewModel';

/** 状态栏高度。28vp 是 2in1 上「一行小字能看清」的最小值。 */
const BAR_HEIGHT: number = 28;

/**
 * 底部状态栏：把所有「只读的全局状态」收敛到一行。
 *
 * 参照 Notepad 的状态栏：常驻、占位（不浮层、不遮挡列表最后一行）、只展示不交互。
 * 操作类控件（筛选、排序、显示数量）留在筛选条，这里不放任何按钮 ——
 * 一旦放了按钮，用户就会期待它可交互，状态栏的「安静」就破了。
 *
 * 五块信息，顺序与语义固定：
 * ```
 * 扫描时间 2026-12-05 12:30 │ 扫描用时 5.5s │ 已索引 208521 个文件 │ 匹配 1247 个 │ 搜索用时 2ms
 * ```
 *
 * 为什么扫描时间要带年月日：应用可能被挂在后台好几天，只显示 `12:30`
 * 会让人误以为是今天扫的。格式固定不省略，避免宽度跳动。
 *
 * **刷新方式（实测约束）**：在本工程的 ArkUI 版本上，子 `@ComponentV2` 无论是
 * 持有 `@Param vm` 读它的 `@Trace` 字段，还是由父页面传原始值，都不会随 vm
 * 字段变化重建（已用设备日志证实：父页面已拿到新值，本组件仍未重建）。
 * 唯一可靠的做法是「写组件自己的 @Local」：本组件自己定时把 vm 的值拉进
 * 自有 @Local，自身状态变化必然触发重绘。250ms 与扫描轮询同量级，开销可忽略。
 */
@ComponentV2
export struct StatusBar {
  @Require @Param vm: SearchViewModel;

  @Local scanAtMs: number = 0;
  @Local scanCostMs: number = 0;
  @Local indexedCount: number = 0;
  @Local matchedCount: number = 0;
  @Local searchCostMs: number = 0;
  @Local scanning: boolean = false;
  @Local authorized: boolean = false;
  @Local calibrating: boolean = false;
  @Local calibrationPercent: number = 0;

  /** 自身拉取定时器：把 vm 的值同步进 @Local。 */
  private timer: number = -1;

  aboutToAppear(): void {
    // 先同步一次，避免首帧是空值；之后自己定时把 vm 的值拉进自有 @Local。
    this.sync();
    this.timer = setInterval((): void => {
      this.sync();
    }, 250) as number;
  }

  aboutToDisappear(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  /** 把 vm 的状态抄进自己的 @Local：写自身状态才会触发本组件重绘。 */
  private sync(): void {
    this.scanAtMs = this.vm.lastScanAtMs;
    this.scanCostMs = this.vm.scanCostMs;
    this.indexedCount = this.vm.indexedCount;
    this.matchedCount = this.vm.totalMatched;
    this.searchCostMs = this.vm.searchCostMs;
    this.scanning = this.vm.scanning;
    this.authorized = this.vm.authorized;
    this.calibrating = this.vm.calibrating;
    this.calibrationPercent = this.vm.calibrationPercent();
  }

  /** 把毫秒时间戳格式化成 `2026-12-05 12:30`。 */
  private formatScanAt(ms: number): string {
    if (ms <= 0) {
      return '--';
    }
    const d: Date = new Date(ms);
    const pad = (n: number): string => (n < 10 ? `0${n}` : `${n}`);
    return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ` +
      `${pad(d.getHours())}:${pad(d.getMinutes())}`;
  }

  private formatCost(ms: number): string {
    if (ms <= 0) {
      return '--';
    }
    if (ms < 1000) {
      return `${Math.round(ms)}ms`;
    }
    return `${(ms / 1000).toFixed(1)}s`;
  }

  /** 一块「标签 值」文本。标签弱化，值稍强：用户扫一眼先看数字。 */
  @Builder
  block(label: string, value: string) {
    Row({ space: 4 }) {
      Text(label)
        .fontSize(AppText.caption)
        .fontColor(AppColor.textTertiary)
      Text(value)
        .fontSize(AppText.caption)
        .fontColor(AppColor.textSecondary)
    }
  }

  @Builder
  separator() {
    Text('│')
      .fontSize(AppText.caption)
      .fontColor(AppColor.textTertiary)
      .margin({ left: AppSpace.sm, right: AppSpace.sm })
  }

  build() {
    // 单行不换行：窗口再窄也保持一条，宁可末尾被裁也不折成两行
    // （折行会让列表高度跟着变，滚动位置会跳）。
    Row() {
      if (!this.authorized) {
        this.block('未选择索引目录，点右上角「目录」开始', '')
      } else {
        if (this.scanning) {
          this.block('扫描状态', '正在扫描…')
        } else {
          this.block('扫描时间', this.formatScanAt(this.scanAtMs))
          this.separator()
          this.block('扫描用时', this.formatCost(this.scanCostMs))
        }
        this.separator()
        this.block('已索引', `${this.indexedCount} 个文件`)
        // 名字已全、只是大小/时间还在后台补：如实标出来。
        // 不标的话用户看到一屏 `--` 会以为是 bug，而实际上这是设计中的中间态。
        if (this.calibrating) {
          this.separator()
          this.block('校准大小与时间', `${this.calibrationPercent}%`)
        }
        this.separator()
        this.block('匹配', `${this.matchedCount} 个`)
        if (this.searchCostMs > 0) {
          this.separator()
          this.block('搜索用时', this.formatCost(this.searchCostMs))
        }
      }
      // 占满剩余宽度：让内容左对齐，同时撑住整条高度。
      Blank()
    }
    .width('100%')
    .height(BAR_HEIGHT)
    .padding({ left: AppSize.gutter, right: AppSize.gutter })
    .backgroundColor(AppColor.page)
    // 顶部一条极细分割线，和列表内容区分开（列表最后一行可能没有分割线）。
    .border({ width: { top: 0.5 }, color: { top: AppColor.divider } })
    .clip(true)
  }
}
