import { AppColor, AppText } from '../common/theme/AppTheme';

/** Phase 1 扫描期间文字轻柔呼吸半周期（ms）。 */
const PULSE_HALF_MS: number = 850;

/**
 * 左侧边栏底部极简索引状态栏（Apple Mail / Linear 风格）：
 * - 常态：无分割线、无边框、仅一行 11vp 浅灰数字（如「117 万项」），默认不显示刷新按钮；
 * - 悬停：右侧轻柔淡入极小刷新图标，点击触发增量刷新；
 * - 刷新中（Phase 1）：文字平稳切换为「正在更新…」并伴随极轻呼吸透明度；完成后直接静默回落最新数字，
 *   无强行转圈、无绿勾闪烁、无「已更新」割裂动效；
 * - 后台校准（Phase 2）：保持显示最新数字不动不闪，仅悬停提示「后台同步文件信息中，不影响搜索」，
 *   同时锁定刷新防止重复触发。
 */
@ComponentV2
export struct IndexStatusPill {
  @Param authorized: boolean = false;
  @Param selectedCount: number = 0;
  @Param scanning: boolean = false;
  @Param calibrating: boolean = false;
  @Param indexedCount: number = 0;
  /** 最近一次扫描错误摘要（空串表示无错误）。 */
  @Param scanError: string = '';
  /** 最近一次扫描中未能建立索引的条目数（> 0 表示部分失败）。 */
  @Param failedCount: number = 0;
  /** 最近一轮扫描是否真正成功收尾（保留参数兼容，静默完成态无需弹绿勾）。 */
  @Param lastScanSucceeded: boolean = true;
  /** 重扫节流冷却中（由 VM 的 800ms 定时器响应式维护）。 */
  @Param rescanCooldownActive: boolean = false;
  @Event onRescan: () => boolean = (): boolean => true;

  @Local rowHovered: boolean = false;
  @Local showTip: boolean = false;
  @Local pulseDim: boolean = false;

  private pulseTimer: number = -1;

  aboutToAppear(): void {
    this.syncPulse();
  }

  aboutToDisappear(): void {
    this.stopPulse();
  }

  @Monitor('scanning')
  onScanningChanged(): void {
    this.syncPulse();
  }

  private syncPulse(): void {
    if (this.scanning) {
      this.showTip = false;
      if (this.pulseTimer < 0) {
        this.pulseDim = true;
        this.pulseTimer = setInterval((): void => {
          this.pulseDim = !this.pulseDim;
        }, PULSE_HALF_MS) as number;
      }
    } else {
      this.stopPulse();
    }
  }

  private stopPulse(): void {
    if (this.pulseTimer >= 0) {
      clearInterval(this.pulseTimer);
      this.pulseTimer = -1;
    }
    this.pulseDim = false;
  }

  private countLabel(): string {
    if (!this.authorized) {
      return '未授权目录';
    }
    if (this.selectedCount === 0) {
      return '未选目录';
    }
    if (this.indexedCount >= 10000) {
      const wan: string = (this.indexedCount / 10000).toFixed(1).replace(/\.0$/, '');
      return `${wan} 万项`;
    }
    return `${this.indexedCount} 项`;
  }

  private hasPartialFailure(): boolean {
    const err: string = this.scanError.trim();
    if (this.failedCount > 0 && err.indexOf('all roots failed') !== 0) {
      return true;
    }
    return err.indexOf('partial scan') === 0 || err.indexOf('部分文件读取失败') === 0;
  }

  private hasFatalError(): boolean {
    return this.scanError.trim().length > 0 && !this.hasPartialFailure();
  }

  private hasIssue(): boolean {
    return !this.scanning && !this.calibrating && (this.hasFatalError() || this.hasPartialFailure());
  }

  private issueColor(): ResourceColor {
    return this.hasFatalError() ? AppColor.alert : AppColor.warning;
  }

  private formatScanError(raw: string): string {
    const trimmed: string = raw.trim();
    if (trimmed.length === 0) {
      return '';
    }
    const low: string = trimmed.toLowerCase();
    if (low.indexOf('all roots failed') === 0) {
      if (low.indexOf('permission') >= 0) {
        return '所选目录权限不足，请检查授权后重试';
      }
      if (low.indexOf('notfound') >= 0 || low.indexOf('not found') >= 0) {
        return '所选目录不存在或已被移除';
      }
      return '所选目录均无法读取，请检查权限后重试';
    }
    if (low.indexOf('partial scan') === 0) {
      return this.failedCount > 0
        ? `有 ${this.failedCount} 个项目无法读取`
        : '部分目录无法读取';
    }
    if (low.indexOf('permissiondenied') >= 0 || low.indexOf('permission denied') >= 0) {
      return '权限不足，无法读取部分目录';
    }
    return trimmed.length > 80 ? `${trimmed.slice(0, 80)}…` : trimmed;
  }

  private issueDetail(): string {
    if (this.hasFatalError()) {
      const detail: string = this.formatScanError(this.scanError);
      return `更新失败：${detail}。点击重试`;
    }
    if (this.failedCount > 0) {
      return `有 ${this.failedCount} 个项目未能建立索引，点击刷新重试`;
    }
    const detail: string = this.formatScanError(this.scanError);
    return `部分索引未能完成：${detail}。点击刷新重试`;
  }

  private tipMessage(): string {
    if (this.hasIssue()) {
      return this.issueDetail();
    }
    if (this.scanning) {
      return '正在建立文件索引';
    }
    if (this.calibrating) {
      return '后台同步文件信息中，不影响搜索';
    }
    if (!this.authorized) {
      return '尚未授权个人目录';
    }
    if (this.selectedCount === 0) {
      return '请先在顶栏「范围」中选择索引目录';
    }
    if (this.rescanCooldownActive) {
      return '刷新过于频繁，请稍后再试';
    }
    return '点击增量刷新索引';
  }

  private canClick(): boolean {
    return this.authorized && this.selectedCount > 0 && !this.scanning && !this.calibrating
      && !this.rescanCooldownActive;
  }

  private handleTap(): void {
    if (!this.canClick()) {
      return;
    }
    this.showTip = false;
    this.onRescan();
  }

  private textColor(): ResourceColor {
    if (this.hasIssue()) {
      return this.issueColor();
    }
    if (this.scanning || (this.rowHovered && this.canClick())) {
      return AppColor.textSecondary;
    }
    return AppColor.textTertiary;
  }

  private displayLabel(): string {
    if (this.scanning) {
      return '正在更新…';
    }
    if (this.hasFatalError()) {
      return '更新失败';
    }
    if (this.hasPartialFailure()) {
      return this.failedCount > 0 ? `未索引 ${this.failedCount} 项` : '部分失败';
    }
    return this.countLabel();
  }

  build() {
    Row({ space: 6 }) {
      Text(this.displayLabel())
        .fontSize(AppText.micro)
        .fontWeight(this.hasIssue() ? FontWeight.Medium : FontWeight.Regular)
        .fontColor(this.textColor())
        .opacity(this.scanning ? (this.pulseDim ? 0.48 : 0.92) : 1.0)
        .animation({ duration: this.scanning ? PULSE_HALF_MS : 180, curve: Curve.EaseInOut })
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)

      SymbolGlyph($r('sys.symbol.arrow_clockwise'))
        .fontSize(12)
        .fontColor([this.hasIssue() ? this.issueColor() : AppColor.iconSecondary])
        .opacity((this.rowHovered && this.canClick()) ? 0.8 : 0.0)
        .animation({ duration: 150, curve: Curve.EaseOut })
    }
    .id('index_status_pill')
    .width('100%')
    .height(24)
    .padding({ left: 8, right: 6 })
    .borderRadius(6)
    .backgroundColor(Color.Transparent)
    .opacity(this.authorized ? 1.0 : 0.6)
    .alignItems(VerticalAlign.Center)
    .focusable(this.canClick())
    .accessibilityText(this.tipMessage())
    .onHover((isHover: boolean) => {
      this.rowHovered = isHover;
      this.showTip = isHover;
    })
    .bindPopup(this.showTip, {
      message: this.tipMessage(),
      placement: Placement.Top,
      enableArrow: true,
      focusable: false,
      mask: false,
      autoCancel: true,
      onStateChange: (e) => {
        if (!e.isVisible) {
          this.showTip = false;
        }
      },
    })
    .onClick(() => {
      this.handleTap();
    })
  }
}
