import { KeyCode } from '@kit.InputKit';
import { AppColor, AppRadius } from '../common/theme/AppTheme';
import { HotkeyRecorder, RECORDER_HINT, RecorderKeyInput, RecorderOutcome } from '../domain/HotkeyRecorder';
import { HOTKEY_PRESETS, HotkeySpec } from '../domain/QuickLauncherPolicy';
import { QuickLauncherCoordinator } from '../data/service/QuickLauncherCoordinator';

const RECORDER_FOCUS_ID: string = 'hotkey_recorder_anchor';
/** 刚进入录制的短暂宽限：避免点击「录制」瞬间的焦点切换被误判为失焦取消。 */
const BLUR_GRACE_MS: number = 350;

/**
 * 闪搜偏好设置抽屉（纯 ArkUI V2）：
 * - 快速搜索热键：「常用组合」一键切换（保证任何环境都能改）+「录制」自定义；
 * - 「关闭主窗口隐藏到托盘」开关。
 */
@ComponentV2
export struct LauncherSettingsSheet {
  @Param sheetWidth: number = 380;
  @Event onClose: () => void = () => {};

  @Local activeHotkeyLabel: string = QuickLauncherCoordinator.getActiveHotkeyLabel();
  @Local usingCustom: boolean = QuickLauncherCoordinator.isUsingCustomHotkey();
  @Local closeToTray: boolean = QuickLauncherCoordinator.isCloseToTrayEnabled();
  @Local recording: boolean = false;
  @Local liveHint: string = RECORDER_HINT;
  @Local feedbackText: string = '';
  @Local feedbackIsError: boolean = false;

  private recorder: HotkeyRecorder = new HotkeyRecorder();
  private recordStartAt: number = 0;

  aboutToAppear(): void {
    this.syncFromCoordinator();
  }

  aboutToDisappear(): void {
    this.cancelRecording(true);
  }

  private syncFromCoordinator(): void {
    this.activeHotkeyLabel = QuickLauncherCoordinator.getActiveHotkeyLabel();
    this.usingCustom = QuickLauncherCoordinator.isUsingCustomHotkey();
    this.closeToTray = QuickLauncherCoordinator.isCloseToTrayEnabled();
  }

  private startRecording(): void {
    this.recording = true;
    this.recordStartAt = Date.now();
    this.recorder.reset();
    this.liveHint = RECORDER_HINT;
    this.feedbackText = '';
    this.feedbackIsError = false;
    // 录制期间暂挂当前全局热键，避免按下原热键时被系统抢先消费
    QuickLauncherCoordinator.pauseHotkeyForRecording();
    setTimeout(() => {
      try {
        this.getUIContext().getFocusController().requestFocus(RECORDER_FOCUS_ID);
      } catch (_err) {
        // ignore
      }
    }, 30);
  }

  /** 结束录制；resumeHotkey 为 true 时恢复被暂挂的全局热键（取消/失焦/离开页面）。 */
  private cancelRecording(resumeHotkey: boolean): void {
    if (!this.recording) {
      return;
    }
    this.recording = false;
    this.recorder.reset();
    this.liveHint = RECORDER_HINT;
    if (resumeHotkey) {
      QuickLauncherCoordinator.resumeHotkeyAfterRecording().then(() => {
        this.syncFromCoordinator();
      });
    }
  }

  private readModifier(event: KeyEvent, name: string): boolean {
    try {
      if (event.getModifierKeyState !== undefined) {
        return event.getModifierKeyState([name]);
      }
    } catch (_err) {
      // ignore
    }
    return false;
  }

  private handleRecorderKey(event: KeyEvent): void {
    if (!this.recording) {
      return;
    }
    const input: RecorderKeyInput = {
      keyCode: event.keyCode,
      isDown: event.type === KeyType.Down,
      ctrl: this.readModifier(event, 'Ctrl'),
      alt: this.readModifier(event, 'Alt'),
      shift: this.readModifier(event, 'Shift')
    };
    const out: RecorderOutcome = this.recorder.feed(input);
    if (out.kind === 'ignored') {
      return;
    }
    event.stopPropagation();
    if (out.kind === 'preview') {
      this.liveHint = out.label;
    } else if (out.kind === 'cancelled') {
      this.cancelRecording(true);
    } else if (out.kind === 'rejected') {
      this.feedbackIsError = true;
      this.feedbackText = out.reason;
    } else if (out.kind === 'captured' && out.spec !== null) {
      this.cancelRecording(false);
      this.applySpec(out.spec);
    }
  }

  /** 应用一个热键（录制结果或常用组合）。失败时回滚并恢复原热键，保证全局热键永不丢失。 */
  private async applySpec(spec: HotkeySpec): Promise<void> {
    const res = await QuickLauncherCoordinator.updateCustomHotkey(spec);
    if (!res.ok) {
      await QuickLauncherCoordinator.resumeHotkeyAfterRecording();
    }
    this.syncFromCoordinator();
    if (res.ok) {
      this.feedbackIsError = false;
      this.feedbackText = `已生效：${spec.label}`;
    } else {
      this.feedbackIsError = true;
      this.feedbackText = res.errorMessage ? res.errorMessage : '热键注册失败，已保留原热键';
    }
  }

  private async handleResetHotkey(): Promise<void> {
    this.cancelRecording(false);
    const res = await QuickLauncherCoordinator.resetDefaultHotkey();
    this.syncFromCoordinator();
    if (res.ok && res.activeSpec) {
      this.feedbackIsError = false;
      this.feedbackText = `已恢复默认：${res.activeSpec.label}`;
    } else {
      this.feedbackIsError = true;
      this.feedbackText = res.errorMessage ? res.errorMessage : '恢复默认热键失败';
    }
  }

  build() {
    Column() {
      // 顶栏
      Row() {
        Text('偏好设置')
          .fontSize(15)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColor.textPrimary)
        Blank()
        Stack() {
          SymbolGlyph($r('sys.symbol.xmark'))
            .fontSize(13)
            .fontColor([AppColor.iconSecondary])
        }
        .width(28)
        .height(28)
        .borderRadius(8)
        .hoverEffect(HoverEffect.Highlight)
        .onClick(() => {
          this.cancelRecording(true);
          this.onClose();
        })
      }
      .width('100%')
      .height(52)
      .padding({ left: 20, right: 16 })
      .alignItems(VerticalAlign.Center)

      Divider().strokeWidth(0.5).color(AppColor.divider)

      Column({ space: 22 }) {
        // 全局快速搜索热键
        Column({ space: 12 }) {
          Text('快速搜索热键')
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColor.textPrimary)

          Text('在任意桌面或应用中按下此组合键，立即唤起或收起悬浮搜索框。')
            .fontSize(12)
            .fontColor(AppColor.textSecondary)
            .lineHeight(18)

          // 当前热键 + 录制
          Row({ space: 10 }) {
            Row() {
              Text(this.recording ? this.liveHint : this.activeHotkeyLabel)
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.recording ? AppColor.textEmphasize : AppColor.textPrimary)
            }
            .id(RECORDER_FOCUS_ID)
            .focusable(true)
            .focusOnTouch(true)
            .layoutWeight(1)
            .height(36)
            .padding({ left: 12, right: 12 })
            .borderRadius(AppRadius.field)
            .backgroundColor(this.recording ? AppColor.select : AppColor.rowHover)
            .border({
              width: 1,
              color: this.recording ? AppColor.selectBorder : AppColor.cardBorder
            })
            .alignItems(VerticalAlign.Center)
            .onClick(() => {
              if (!this.recording) {
                this.startRecording();
              }
            })
            .onBlur(() => {
              if (this.recording && Date.now() - this.recordStartAt > BLUR_GRACE_MS) {
                this.cancelRecording(true);
              }
            })
            .onKeyEvent((event: KeyEvent) => {
              this.handleRecorderKey(event);
            })

            Button(this.recording ? '取消' : '录制')
              .type(ButtonType.Normal)
              .height(36)
              .fontSize(12.5)
              .fontColor(this.recording ? AppColor.textSecondary : AppColor.textEmphasize)
              .backgroundColor(AppColor.rowHover)
              .borderRadius(AppRadius.field)
              .onClick(() => {
                if (this.recording) {
                  this.cancelRecording(true);
                } else {
                  this.startRecording();
                }
              })
          }
          .width('100%')

          // 常用组合：录制不可用时的可靠兜底
          Text('常用组合')
            .fontSize(12)
            .fontColor(AppColor.textTertiary)
          Flex({ wrap: FlexWrap.Wrap }) {
            ForEach(HOTKEY_PRESETS, (preset: HotkeySpec) => {
              Text(preset.label)
                .fontSize(12)
                .fontWeight(this.activeHotkeyLabel === preset.label ? FontWeight.Medium : FontWeight.Normal)
                .fontColor(this.activeHotkeyLabel === preset.label ? AppColor.textEmphasize : AppColor.textSecondary)
                .padding({ left: 11, right: 11, top: 6, bottom: 6 })
                .margin({ right: 8, bottom: 8 })
                .borderRadius(AppRadius.pill)
                .backgroundColor(this.activeHotkeyLabel === preset.label ? AppColor.rowSelected : AppColor.rowHover)
                .hoverEffect(HoverEffect.Highlight)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                .onClick(() => {
                  this.cancelRecording(false);
                  this.applySpec(preset);
                })
            }, (preset: HotkeySpec) => preset.label)
          }
          .width('100%')

          Row() {
            if (this.feedbackText.length > 0) {
              Text(this.feedbackText)
                .fontSize(11.5)
                .fontColor(this.feedbackIsError ? AppColor.danger : AppColor.success)
                .layoutWeight(1)
            } else {
              Blank()
            }

            if (this.usingCustom) {
              Text('恢复默认')
                .fontSize(12)
                .fontColor(AppColor.textEmphasize)
                .onClick(() => {
                  this.handleResetHotkey();
                })
            }
          }
          .width('100%')
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)

        Divider().strokeWidth(0.5).color(AppColor.divider)

        // 系统托盘常驻
        Row({ space: 12 }) {
          Column({ space: 4 }) {
            Text('关闭主窗口时隐藏到托盘')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor(AppColor.textPrimary)
            Text('保持内存索引后台常驻，随时通过全局热键秒搜。')
              .fontSize(12)
              .fontColor(AppColor.textSecondary)
              .lineHeight(17)
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

          Toggle({ type: ToggleType.Switch, isOn: this.closeToTray })
            .selectedColor(AppColor.brand)
            .onChange((isOn: boolean) => {
              this.closeToTray = isOn;
              QuickLauncherCoordinator.setCloseToTray(isOn);
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 20, bottom: 20 })
      .layoutWeight(1)
    }
    .width(this.sheetWidth)
    .height('100%')
    .focusable(true)
    .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
    .border({ width: { left: 0.5 }, color: AppColor.divider })
    .shadow({ radius: 24, color: AppColor.sheetShadow, offsetX: -4, offsetY: 0 })
    .onKeyEvent((event: KeyEvent) => {
      this.handleRecorderKey(event);
    })
  }
}
