import { AppColor, AppRadius, AppText } from '../common/theme/AppTheme';

/** 最短完整视觉刷新周期（ms）：即便真实扫描仅耗时 1ms，也保证完整从容地转满一圈，避免闪烁。 */
const SPIN_CYCLE_MS: number = 1000;
/** 扫描成功态停留时长（ms）：左侧「扫描完成」与右侧绿色打勾同步展示并同步退场。 */
const DONE_FLASH_MS: number = 1000;

/**
 * 顶栏一体化索引状态胶囊 + 内嵌刷新按钮（整个胶囊可点击，不再只有 24×24 图标热区）：
 * - 忙碌态（至少转满一圈 1000ms）：左「扫描中 / 校验中」+ 右刷新图标顺时针旋转，胶囊宽度稳定无抖动；
 * - 成功态（严格同步停留 1000ms）：左「扫描完成」+ 右平滑切换为绿色对号；仅当 `lastScanSucceeded` 为真时才进入，
 *   中途清空范围/取消失败只会回到静息态，绝不再误报成功；
 * - 失败/部分失败：`scanError` 非空显示红色「扫描失败」，`failedCount > 0` 显示琥珀色「未索引 N 项」，
 *   悬停/点击可查看详情并重新扫描；
 * - 仅做视觉与无障碍反馈，不持有任何完成回调。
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
  /** 最近一轮扫描是否真正成功收尾；中途清空范围/换代取消时为 false。 */
  @Param lastScanSucceeded: boolean = true;
  /** 重扫节流冷却中（由 VM 的 800ms 定时器响应式维护）。 */
  @Param rescanCooldownActive: boolean = false;
  /** 窄窗紧凑模式：隐藏左侧计数文案，仅保留刷新图标与无障碍状态。 */
  @Param compact: boolean = false;
  @Event onRescan: () => boolean = (): boolean => true;

  @Local pillHovered: boolean = false;
  @Local showTip: boolean = false;
  @Local spinAngle: number = 0;
  /** 展示层最短忙碌保底态，确保极快扫描也能呈现完整一圈旋转。 */
  @Local visualHold: boolean = false;
  /** 忙碌阶段文案快照：避免 calibrating 刚结束、visualHold 仍在补完最后一圈时回跳成「扫描中」。 */
  @Local busyLabel: string = '扫描中';
  /** 扫描成功瞬态（1000ms）：左侧「扫描完成」与右侧打勾严格同步出现和消失。 */
  @Local doneFlash: boolean = false;
  /** 静息态「共 N 项」实测宽度：扫描期间锁定该宽度使「扫描中/校验中/扫描完成」居中不缩窄。 */
  private measuredIdleWidth: number = 0;
  @Local lockedWidth: number = 0;

  private busyStartedAt: number = 0;
  private spinTimer: number = -1;
  private holdTimer: number = -1;
  private doneTimer: number = -1;

  aboutToAppear(): void {
    this.syncBusyAnimations();
  }

  aboutToDisappear(): void {
    this.stopAllTimers();
  }

  @Monitor('scanning', 'calibrating', 'lastScanSucceeded')
  onBusyChanged(): void {
    this.syncBusyAnimations();
  }

  private countLabel(): string {
    if (this.selectedCount === 0) {
      return '未选目录';
    }
    if (this.indexedCount >= 10000) {
      const wan: string = (this.indexedCount / 10000).toFixed(1).replace(/\.0$/, '');
      return `共 ${wan} 万项`;
    }
    return `共 ${this.indexedCount} 项`;
  }

  /**
   * 部分失败（琥珀色）：仍有可用索引，但存在未索引条目/目录。
   * 核心层约定：失败条目计数 > 0 且不是全部根失败；或引擎错误以 `partial scan` 开头（浅扫描降级）。
   */
  private hasPartialFailure(): boolean {
    const err: string = this.scanError.trim();
    if (this.failedCount > 0 && err.indexOf('all roots failed') !== 0) {
      return true;
    }
    return err.indexOf('partial scan') === 0 || err.indexOf('部分文件读取失败') === 0;
  }

  /** 致命扫描失败（红色）：存在错误摘要且不属于可降级的部分失败。 */
  private hasFatalError(): boolean {
    return this.scanError.trim().length > 0 && !this.hasPartialFailure();
  }

  private hasIssue(): boolean {
    return !this.isRealBusy() && !this.doneFlash && (this.hasFatalError() || this.hasPartialFailure());
  }

  private issueColor(): ResourceColor {
    return this.hasFatalError() ? AppColor.alert : AppColor.warning;
  }

  /** 将引擎原始错误（含英文前缀）统一转为简洁中文说明，不把技术前缀直接暴露给用户。 */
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
      return `扫描失败：${detail}。点击重新扫描`;
    }
    if (this.failedCount > 0) {
      return `有 ${this.failedCount} 个项目未能建立索引，点击重新扫描`;
    }
    const detail: string = this.formatScanError(this.scanError);
    return `部分索引未能完成：${detail}。点击重新扫描`;
  }

  private tipMessage(): string {
    if (this.hasIssue()) {
      return this.issueDetail();
    }
    if (this.isVisualBusy()) {
      return this.busyLabel === '校验中' ? '正在后台校验文件大小与修改时间' : '正在扫描索引，请稍候';
    }
    if (this.doneFlash) {
      return '扫描完成';
    }
    if (!this.authorized) {
      return '尚未授权，无法刷新索引';
    }
    if (this.selectedCount === 0) {
      return '未选择搜索范围，无法刷新索引';
    }
    if (this.rescanCooldownActive) {
      return '刷新过于频繁，请稍后再试';
    }
    return `${this.countLabel()}，点击重新扫描索引`;
  }

  private accessibilityLabel(): string {
    if (this.isVisualBusy()) {
      return this.busyLabel === '校验中' ? '正在校验索引元数据，暂不可刷新' : '正在扫描索引，暂不可刷新';
    }
    if (this.doneFlash) {
      return '扫描完成';
    }
    if (this.hasFatalError()) {
      return `扫描失败：${this.formatScanError(this.scanError)}。按回车重新扫描`;
    }
    if (this.hasPartialFailure()) {
      return this.failedCount > 0
        ? `部分失败，有 ${this.failedCount} 个项目未能建立索引。按回车重新扫描`
        : `部分失败：${this.formatScanError(this.scanError)}。按回车重新扫描`;
    }
    if (!this.authorized) {
      return '尚未授权，无法刷新索引';
    }
    if (this.selectedCount === 0) {
      return '未选择搜索范围，无法刷新索引';
    }
    if (this.rescanCooldownActive) {
      return '刷新过于频繁，请稍后再试';
    }
    return `${this.countLabel()}，按回车重新扫描索引`;
  }

  private isRealBusy(): boolean {
    return this.scanning || this.calibrating;
  }

  private isVisualBusy(): boolean {
    return this.isRealBusy() || this.visualHold;
  }

  private canClick(): boolean {
    // 后台校准阶段（calibrating）允许随时手动重扫；命名空间扫描、节流冷却、忙碌视觉保底与成功闪现期间禁用。
    const scanHold: boolean = this.visualHold && !this.calibrating;
    return this.authorized && this.selectedCount > 0 && !this.scanning && !this.rescanCooldownActive
      && !scanHold && !this.doneFlash;
  }

  /** 启动至少一圈的视觉刷新态（用户点击刷新时立即调用）。 */
  private beginVisualCycle(): void {
    this.clearDoneTimer();
    this.doneFlash = false;
    this.showTip = false;
    this.busyLabel = '扫描中';
    if (this.holdTimer >= 0) {
      clearTimeout(this.holdTimer);
      this.holdTimer = -1;
    }
    if (!this.visualHold) {
      if (this.measuredIdleWidth > 0) {
        this.lockedWidth = Math.max(54, this.measuredIdleWidth);
      }
      this.busyStartedAt = Date.now();
      this.visualHold = true;
    }
    this.ensureSpinRunning();
    this.scheduleHoldRelease();
  }

  private scheduleHoldRelease(): void {
    if (this.holdTimer >= 0) {
      clearTimeout(this.holdTimer);
      this.holdTimer = -1;
    }
    const elapsed: number = Math.max(0, Date.now() - this.busyStartedAt);
    // 按 SPIN_CYCLE_MS 取模补足当前正在转的那一圈，避免超过 1000ms 时中途硬回弹。
    const mod: number = elapsed % SPIN_CYCLE_MS;
    const remaining: number = elapsed < SPIN_CYCLE_MS
      ? SPIN_CYCLE_MS - elapsed
      : (mod === 0 ? 0 : SPIN_CYCLE_MS - mod);
    this.holdTimer = setTimeout((): void => {
      this.holdTimer = -1;
      if (!this.isRealBusy()) {
        // 只有整轮扫描真正成功（核心层已保证成功 ⇔ 无错误且无失败条目）才展示绿勾；
        // 中途清空范围、换代取消、错误或部分失败时安静回到真实状态（红色「扫描失败」/ 琥珀色「未索引 N 项」）。
        if (this.lastScanSucceeded) {
          this.finishCycleToDone();
        } else {
          this.finishCycleAborted();
        }
      }
    }, remaining) as number;
  }

  /** 忙碌周期完整结束后，平滑过渡切入 1000ms 的「扫描完成」视觉反馈态。 */
  private finishCycleToDone(): void {
    if (!this.lastScanSucceeded) {
      this.finishCycleAborted();
      return;
    }
    this.stopSpinLoop();
    this.spinAngle = 0;
    this.getUIContext().animateTo({ duration: 260, curve: Curve.EaseOut }, () => {
      this.visualHold = false;
      this.doneFlash = true;
    });
    this.clearDoneTimer();
    this.doneTimer = setTimeout((): void => {
      this.doneTimer = -1;
      // 1000ms 完成态结束后解锁宽度：若文件数未变则纹丝不动，若增减变化则阻尼平滑缩放至新宽度。
      this.getUIContext().animateTo({ duration: 300, curve: Curve.Friction }, () => {
        this.doneFlash = false;
        this.lockedWidth = 0;
      });
    }, DONE_FLASH_MS) as number;
  }

  /** 非成功收尾：不展示绿勾，直接恢复真实空闲/错误态。 */
  private finishCycleAborted(): void {
    this.stopSpinLoop();
    this.spinAngle = 0;
    this.clearDoneTimer();
    this.getUIContext().animateTo({ duration: 220, curve: Curve.EaseOut }, () => {
      this.visualHold = false;
      this.doneFlash = false;
      this.lockedWidth = 0;
    });
  }

  private syncBusyAnimations(): void {
    if (this.isRealBusy()) {
      this.busyLabel = this.calibrating ? '校验中' : '扫描中';
      this.clearDoneTimer();
      this.doneFlash = false;
      this.showTip = false;
      if (this.holdTimer >= 0) {
        clearTimeout(this.holdTimer);
        this.holdTimer = -1;
      }
      if (!this.visualHold) {
        if (this.measuredIdleWidth > 0) {
          this.lockedWidth = Math.max(54, this.measuredIdleWidth);
        }
        this.busyStartedAt = Date.now();
        this.visualHold = true;
      }
      this.ensureSpinRunning();
    } else if (this.visualHold) {
      // 真实扫描已结束：等待凑足当前完整一圈后再按真实结果切入完成态或错误态。
      this.scheduleHoldRelease();
    } else {
      this.stopSpinLoop();
      this.spinAngle = 0;
    }
  }

  private ensureSpinRunning(): void {
    if (this.spinTimer < 0) {
      this.stepSpin(Curve.EaseInOut);
      this.spinTimer = setInterval((): void => {
        if (this.isRealBusy()) {
          this.stepSpin(Curve.Linear);
        }
      }, SPIN_CYCLE_MS) as number;
    }
  }

  private stepSpin(curve: Curve): void {
    this.getUIContext().animateTo({ duration: SPIN_CYCLE_MS, curve: curve }, () => {
      this.spinAngle += 360;
    });
  }

  private stopSpinLoop(): void {
    if (this.spinTimer >= 0) {
      clearInterval(this.spinTimer);
      this.spinTimer = -1;
    }
  }

  private clearDoneTimer(): void {
    if (this.doneTimer >= 0) {
      clearTimeout(this.doneTimer);
      this.doneTimer = -1;
    }
  }

  private stopAllTimers(): void {
    this.stopSpinLoop();
    this.clearDoneTimer();
    if (this.holdTimer >= 0) {
      clearTimeout(this.holdTimer);
      this.holdTimer = -1;
    }
  }

  private handleTap(): void {
    if (!this.canClick()) {
      return;
    }
    if (this.onRescan()) {
      this.beginVisualCycle();
    }
  }

  private textColor(): ResourceColor {
    if (this.isVisualBusy()) {
      return AppColor.textEmphasize;
    }
    if (this.doneFlash) {
      return AppColor.success;
    }
    if (this.hasIssue()) {
      return this.issueColor();
    }
    return AppColor.textSecondary;
  }

  private displayLabel(): string {
    if (this.isVisualBusy()) {
      return this.busyLabel;
    }
    if (this.doneFlash) {
      return '扫描完成';
    }
    if (this.hasFatalError()) {
      return '扫描失败';
    }
    if (this.hasPartialFailure()) {
      return this.failedCount > 0 ? `未索引 ${this.failedCount} 项` : '部分失败';
    }
    return this.countLabel();
  }

  private buttonTint(): ResourceColor {
    if (this.isVisualBusy()) {
      return AppColor.textEmphasize;
    }
    if (this.hasIssue()) {
      return this.issueColor();
    }
    return AppColor.iconPrimary;
  }

  build() {
    // 一体化单胶囊容器：左侧状态文案 + 右侧内嵌旋转/打勾图标；整枚胶囊都是刷新热区。
    Row({ space: 6 }) {
      if (!this.compact) {
        Stack({ alignContent: Alignment.Center }) {
          if (this.isVisualBusy()) {
            Text(this.busyLabel)
              .textAlign(TextAlign.Center)
              .fontSize(AppText.caption)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.textColor())
              .maxLines(1)
              .transition(
                TransitionEffect.OPACITY
                  .animation({ duration: 200, curve: Curve.EaseOut })
              )
          } else if (this.doneFlash) {
            Text('扫描完成')
              .textAlign(TextAlign.Center)
              .fontSize(AppText.caption)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.textColor())
              .maxLines(1)
              .transition(
                TransitionEffect.OPACITY
                  .combine(TransitionEffect.translate({ y: 3 }))
                  .animation({ duration: 240, curve: Curve.EaseOut })
              )
          } else {
            Text(this.displayLabel())
              .textAlign(TextAlign.Center)
              .fontSize(AppText.caption)
              .fontWeight(this.hasIssue() ? FontWeight.Medium : FontWeight.Regular)
              .fontColor(this.textColor())
              .maxLines(1)
              .transition(
                TransitionEffect.OPACITY
                  .animation({ duration: 220, curve: Curve.Smooth })
              )
          }
        }
        .constraintSize({ minWidth: this.lockedWidth > 0 ? this.lockedWidth : 54 })
        .onAreaChange((_oldArea: Area, newArea: Area) => {
          if (!this.isVisualBusy() && !this.doneFlash && !this.hasIssue()) {
            const w: number = Number(newArea.width);
            if (w > 0) {
              this.measuredIdleWidth = w;
            }
          }
        })

        Divider()
          .vertical(true)
          .height(13)
          .strokeWidth(0.5)
          .color(AppColor.cardBorder)
      }

      // 右侧状态图标：成功打勾 / 旋转刷新箭头；失败与部分失败时改用警示色提示可重试。
      Stack() {
        if (this.doneFlash) {
          SymbolGlyph($r('sys.symbol.checkmark'))
            .fontSize(14)
            .fontColor([AppColor.success])
            .transition(
              TransitionEffect.OPACITY
                .combine(TransitionEffect.scale({ x: 0.5, y: 0.5 }))
                .animation({ duration: 260, curve: Curve.EaseOut })
            )
        } else {
          SymbolGlyph($r('sys.symbol.arrow_clockwise'))
            .fontSize(14)
            .fontColor([this.buttonTint()])
            .rotate({ angle: this.spinAngle })
            .transition(
              TransitionEffect.OPACITY
                .combine(TransitionEffect.scale({ x: 0.65, y: 0.65 }))
                .animation({ duration: 220, curve: Curve.EaseOut })
            )
        }
      }
      .width(24)
      .height(24)
      .borderRadius(7)
      .backgroundColor((this.pillHovered && this.canClick()) ? AppColor.hover : Color.Transparent)
      .opacity(this.doneFlash ? 1.0 : (this.canClick() || this.isVisualBusy() ? 1.0 : 0.6))
      .animation({ duration: 150, curve: Curve.Smooth })
    }
    .id('index_status_pill')
    .height(32)
    .padding({ left: this.compact ? 6 : 12, right: 5 })
    .borderRadius(AppRadius.pill)
    .backgroundColor(AppColor.surface)
    .border({
      width: 0.6,
      color: this.hasIssue() ? this.issueColor() : AppColor.cardBorder,
    })
    .opacity(this.authorized ? 1.0 : 0.55)
    .alignItems(VerticalAlign.Center)
    .enabled(this.canClick())
    .focusable(this.canClick())
    .accessibilityText(this.accessibilityLabel())
    .hoverEffect(HoverEffect.Highlight)
    .onHover((isHover: boolean) => {
      this.pillHovered = isHover;
      this.showTip = isHover && (this.hasIssue() || this.compact);
    })
    .bindPopup(this.showTip, {
      message: this.tipMessage(),
      placement: Placement.Bottom,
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
