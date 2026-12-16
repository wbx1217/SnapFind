import { KeyCode } from '@kit.InputKit';
import { AppColor, AppRadius } from '../common/theme/AppTheme';
import {
  formatSingleKeyLabel,
  isMetaKey,
  isModifierKey,
  normalizeModifierKey,
  validateHotkeySpec
} from '../domain/QuickLauncherPolicy';
import { QuickLauncherCoordinator } from '../data/service/QuickLauncherCoordinator';

const RECORDER_FOCUS_ID: string = 'hotkey_recorder_anchor';

/**
 * 闪搜偏好设置抽屉（纯 ArkUI V2）：
 * - 全局热键一键录制与实时系统冲突校验；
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
  @Local liveHint: string = '';
  @Local feedbackText: string = '';
  @Local feedbackIsError: boolean = false;

  private heldModifiers: Set<number> = new Set<number>();

  aboutToAppear(): void {
    this.syncFromCoordinator();
  }

  private syncFromCoordinator(): void {
    this.activeHotkeyLabel = QuickLauncherCoordinator.getActiveHotkeyLabel();
    this.usingCustom = QuickLauncherCoordinator.isUsingCustomHotkey();
    this.closeToTray = QuickLauncherCoordinator.isCloseToTrayEnabled();
  }

  private startRecording(): void {
    this.recording = true;
    this.heldModifiers.clear();
    this.liveHint = '请按下组合键（如 Alt + Q）';
    this.feedbackText = '';
    this.feedbackIsError = false;
    setTimeout(() => {
      try {
        this.getUIContext().getFocusController().requestFocus(RECORDER_FOCUS_ID);
      } catch (_err) {
        // ignore
      }
    }, 24);
  }

  private cancelRecording(): void {
    this.recording = false;
    this.heldModifiers.clear();
    this.liveHint = '';
  }

  private handleRecorderKey(event: KeyEvent): void {
    if (!this.recording) {
      return;
    }
    const code = event.keyCode;
    const normalizedMod = normalizeModifierKey(code);

    if (normalizedMod !== null) {
      if (event.type === KeyType.Down) {
        this.heldModifiers.add(normalizedMod);
      } else {
        this.heldModifiers.delete(normalizedMod);
      }
      const preview: string[] = [];
      this.heldModifiers.forEach((m: number) => preview.push(formatSingleKeyLabel(m)));
      this.liveHint = preview.length > 0 ? `${preview.join(' + ')} + …` : '请按下组合键（如 Alt + Q）';
      return;
    }

    if (event.type !== KeyType.Down) {
      return;
    }

    if (code === KeyCode.KEYCODE_ESCAPE) {
      this.cancelRecording();
      event.stopPropagation();
      return;
    }

    if (isModifierKey(code) || isMetaKey(code)) {
      return;
    }

    const preKeys: number[] = [];
    this.heldModifiers.forEach((m: number) => preKeys.push(m));
    const validation = validateHotkeySpec(preKeys, code);
    if (!validation.ok || !validation.spec) {
      this.feedbackIsError = true;
      this.feedbackText = validation.reason ? validation.reason : '不支持的组合键';
      return;
    }

    const spec = validation.spec;
    this.cancelRecording();
    QuickLauncherCoordinator.updateCustomHotkey(spec).then((res) => {
      this.syncFromCoordinator();
      if (res.ok) {
        this.feedbackIsError = false;
        this.feedbackText = `已生效：${spec.label}`;
      } else {
        this.feedbackIsError = true;
        this.feedbackText = res.errorMessage ? res.errorMessage : '热键注册失败';
      }
    });
    event.stopPropagation();
  }

  private async handleResetHotkey(): Promise<void> {
    this.cancelRecording();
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
          this.cancelRecording();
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
        Column({ space: 10 }) {
          Text('快速搜索热键')
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColor.textPrimary)

          Text('在任意桌面或应用中按下此组合键，立即唤起或收起悬浮搜索框。')
            .fontSize(12)
            .fontColor(AppColor.textSecondary)
            .lineHeight(18)

          Row({ space: 10 }) {
            Row() {
              Text(this.recording ? this.liveHint : this.activeHotkeyLabel)
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.recording ? AppColor.textEmphasize : AppColor.textPrimary)
            }
            .id(RECORDER_FOCUS_ID)
            .focusable(true)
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
              if (this.recording) {
                this.cancelRecording();
              } else {
                this.startRecording();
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
                  this.cancelRecording();
                } else {
                  this.startRecording();
                }
              })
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
    .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
    .border({ width: { left: 0.5 }, color: AppColor.divider })
    .shadow({ radius: 24, color: AppColor.sheetShadow, offsetX: -4, offsetY: 0 })
  }
}
