import { AppColor, AppRadius, AppText } from '../common/theme/AppTheme';

/** 最短完整视觉刷新周期（ms）：即便真实扫描仅耗时 1ms，也保证完整从容地转满一圈，避免闪烁。 */
const SPIN_CYCLE_MS: number = 1000;
/** 扫描完成态停留时长（ms）：左侧「扫描完成」与右侧绿色打勾同步展示并同步退场。 */
const DONE_FLASH_MS: number = 1000;

/**
 * 顶栏一体化索引状态胶囊 + 内嵌动态刷新按钮：
 * - 忙碌态（至少转满一圈 1000ms）：左「扫描中 / 校验中」+ 右刷新图标顺时针旋转，胶囊宽度稳定无抖动；
 * - 完成态（严格同步停留 1000ms）：左「扫描完成」+ 右平滑切换为绿色对号打勾并触发提示音；
 * - 结束恢复：1000ms 到点后通过阻尼动画平滑将胶囊长度恢复至「共 N 项」的自然宽度。
 */
@ComponentV2
export struct IndexStatusPill {
  @Param authorized: boolean = false;
  @Param selectedCount: number = 0;
  @Param scanning: boolean = false;
  @Param calibrating: boolean = false;
  @Param indexedCount: number = 0;
  @Event onRescan: () => boolean = (): boolean => true;
  /** 「扫描完成 + 绿色打勾」出现瞬间触发，用于与完成提示音严格音画同步。 */
  @Event onDoneReveal: () => void = (): void => {};

  @Local btnHovered: boolean = false;
  @Local spinAngle: number = 0;
  /** 展示层最短忙碌保底态，确保极快扫描也能呈现完整一圈旋转。 */
  @Local visualHold: boolean = false;
  /** 忙碌阶段文案快照：避免 calibrating 刚结束、visualHold 仍在补完最后一圈时回跳成「扫描中」。 */
  @Local busyLabel: string = '扫描中';
  /** 扫描完成瞬态（1000ms）：左侧「扫描完成」与右侧打勾严格同步出现和消失。 */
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

  @Monitor('scanning', 'calibrating')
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

  private isRealBusy(): boolean {
    return this.scanning || this.calibrating;
  }

  private isVisualBusy(): boolean {
    return this.isRealBusy() || this.visualHold;
  }

  private canClick(): boolean {
    // 后台校准阶段（calibrating）允许随时手动重扫，仅在命名空间扫描或完成闪现期间禁用。
    const scanHold: boolean = this.visualHold && !this.calibrating;
    return this.authorized && this.selectedCount > 0 && !this.scanning && !scanHold && !this.doneFlash;
  }

  /** 启动至少一圈的视觉刷新态（用户点击刷新时立即调用）。 */
  private beginVisualCycle(): void {
    this.clearDoneTimer();
    this.doneFlash = false;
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
        this.finishCycleToDone();
      }
    }, remaining) as number;
  }

  /** 忙碌周期完整结束后，平滑过渡切入 1000ms 的「扫描完成 + 绿色打勾」反馈态并触发完成提示音。 */
  private finishCycleToDone(): void {
    this.stopSpinLoop();
    this.onDoneReveal();
    this.getUIContext().animateTo({ duration: 260, curve: Curve.EaseOut }, () => {
      this.visualHold = false;
      this.doneFlash = true;
    });
    this.spinAngle = 0;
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

  private syncBusyAnimations(): void {
    if (this.isRealBusy()) {
      this.busyLabel = this.calibrating ? '校验中' : '扫描中';
      this.clearDoneTimer();
      this.doneFlash = false;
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
      // 真实扫描已结束：等待凑足当前完整一圈后再同步切入「扫描完成 + 打勾」。
      this.scheduleHoldRelease();
    } else {
      this.stopSpinLoop();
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

  build() {
    // 一体化单胶囊容器：左侧状态文案（忙碌期间锁定静息宽度并居中，不缩不抖）+ 右侧内嵌旋转/打勾按钮
    Row({ space: 6 }) {
      Stack({ alignContent: Alignment.Center }) {
        if (this.isVisualBusy()) {
          Text(this.busyLabel)
            .textAlign(TextAlign.Center)
            .fontSize(AppText.caption)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColor.textEmphasize)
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
            .fontColor(AppColor.success)
            .maxLines(1)
            .transition(
              TransitionEffect.OPACITY
                .combine(TransitionEffect.translate({ y: 3 }))
                .animation({ duration: 240, curve: Curve.EaseOut })
            )
        } else {
          Text(this.countLabel())
            .textAlign(TextAlign.Center)
            .fontSize(AppText.caption)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColor.textSecondary)
            .maxLines(1)
            .transition(
              TransitionEffect.OPACITY
                .animation({ duration: 220, curve: Curve.Smooth })
            )
        }
      }
      .constraintSize({ minWidth: this.lockedWidth > 0 ? this.lockedWidth : 54 })
      .onAreaChange((_oldArea: Area, newArea: Area) => {
        if (!this.isVisualBusy() && !this.doneFlash) {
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

      // 容器右侧：内嵌刷新按钮（旋转图标淡出缩隐 → 绿色打勾缩放弹现，1000ms 后平滑切回）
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
            .fontColor([this.isVisualBusy() ? AppColor.textEmphasize : AppColor.iconPrimary])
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
      .accessibilityText('重新扫描索引')
      .backgroundColor((this.btnHovered && this.canClick()) ? AppColor.hover : Color.Transparent)
      .opacity(this.doneFlash ? 1.0 : (this.canClick() ? 1.0 : 0.6))
      .enabled(this.canClick())
      .animation({ duration: 150, curve: Curve.Smooth })
      .onHover((isHover: boolean) => {
        this.btnHovered = isHover;
      })
      .onClick(() => {
        if (!this.canClick()) {
          return;
        }
        if (this.onRescan()) {
          this.beginVisualCycle();
        }
      })
    }
    .height(32)
    .padding({ left: 12, right: 5 })
    .borderRadius(AppRadius.pill)
    .backgroundColor(AppColor.surface)
    .border({ width: 0.6, color: AppColor.cardBorder })
    .opacity(this.authorized ? 1.0 : 0.45)
    .alignItems(VerticalAlign.Center)
  }
}
