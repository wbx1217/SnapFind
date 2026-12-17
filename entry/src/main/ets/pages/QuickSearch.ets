import { common } from '@kit.AbilityKit';
import { KeyCode } from '@kit.InputKit';
import { SearchHit } from 'libfilesearch.so';
import {
  KIND_ALL,
  KIND_DOCUMENT,
  KIND_FOLDER,
  KIND_IMAGE
} from '../common/constants/SearchKinds';
import { AppColor, AppRadius } from '../common/theme/AppTheme';
import { QueryToken } from '../domain/QueryTokens';
import { ReinvokeDecision } from '../domain/QuickSessionState';
import { QuickActionMenu } from '../components/QuickActionMenu';
import { QuickResultRow } from '../components/QuickResultRow';
import { QuickLauncherCoordinator } from '../data/service/QuickLauncherCoordinator';
import { QuickSearchViewModel } from '../viewmodel/QuickSearchViewModel';

const QUICK_INPUT_ID: string = 'quick_search_input';

interface ScopeOption {
  readonly label: string;
  readonly mask: number;
}

const SCOPE_OPTIONS: ScopeOption[] = [
  { label: '全部', mask: KIND_ALL },
  { label: '文档', mask: KIND_DOCUMENT },
  { label: '图片', mask: KIND_IMAGE },
  { label: '文件夹', mask: KIND_FOLDER }
];

/**
 * 闪搜全局快速搜索浮窗（纯 ArkUI V2 极薄视图壳）。
 *
 * - 零态：仅 60vp 单行毛玻璃搜索容器，无热键徽标、无多余推荐列表；
 * - 展开态：打字后平滑动效展开渐进快筛行 + 单列紧凑 Top-7 列表 + 底部移交提示；
 * - 键盘优先：焦点始终留在输入框，支持 ↑↓ / Enter / Ctrl+P / Ctrl+C / Ctrl+Shift+C / Ctrl+K / Ctrl+Enter / Esc。
 */
@Entry
@ComponentV2
struct QuickSearch {
  @Local vm: QuickSearchViewModel = new QuickSearchViewModel();
  private inputController: TextInputController = new TextInputController();
  private ctrlPressed: boolean = false;
  private shiftPressed: boolean = false;

  aboutToAppear(): void {
    this.vm.bindViewCallbacks(
      () => this.focusInput(),
      () => this.selectAllInput()
    );
    QuickLauncherCoordinator.setQuickCallbacks(
      (decision: ReinvokeDecision) => {
        this.ctrlPressed = false;
        this.shiftPressed = false;
        this.vm.onActivated(decision);
      },
      () => this.vm.hasInput()
    );
    this.focusInput();
  }

  aboutToDisappear(): void {
    QuickLauncherCoordinator.setQuickCallbacks(null, null);
    this.vm.destroy();
  }

  private getHostCtx(): common.UIAbilityContext | undefined {
    return this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
  }

  private focusInput(): void {
    setTimeout(() => {
      try {
        this.getUIContext().getFocusController().requestFocus(QUICK_INPUT_ID);
      } catch (_err) {
        // ignore
      }
    }, 24);
  }

  private selectAllInput(): void {
    setTimeout(() => {
      try {
        if (this.vm.query.length > 0) {
          this.inputController.setTextSelection(0, this.vm.query.length);
        }
      } catch (_err) {
        // ignore
      }
    }, 48);
  }

  private readModifier(event: KeyEvent, name: string, fallback: boolean): boolean {
    try {
      if (event.getModifierKeyState !== undefined) {
        return event.getModifierKeyState([name]);
      }
    } catch (_err) {
      // ignore
    }
    return fallback;
  }

  private handleKeyEvent(event: KeyEvent): void {
    if (event.keyCode === KeyCode.KEYCODE_CTRL_LEFT || event.keyCode === KeyCode.KEYCODE_CTRL_RIGHT) {
      this.ctrlPressed = event.type === KeyType.Down;
      return;
    }
    if (event.keyCode === KeyCode.KEYCODE_SHIFT_LEFT || event.keyCode === KeyCode.KEYCODE_SHIFT_RIGHT) {
      this.shiftPressed = event.type === KeyType.Down;
      return;
    }
    if (event.type !== KeyType.Down) {
      return;
    }
    if (this.vm.imeComposing) {
      return;
    }

    const ctrl = this.readModifier(event, 'Ctrl', this.ctrlPressed);
    const shift = this.readModifier(event, 'Shift', this.shiftPressed);

    if (event.keyCode === KeyCode.KEYCODE_ESCAPE) {
      if (this.vm.actionMenuOpen) {
        this.vm.closeActionMenu();
      } else {
        QuickLauncherCoordinator.hideQuickSearch('escape');
      }
      event.stopPropagation();
      return;
    }

    if (event.keyCode === KeyCode.KEYCODE_DPAD_DOWN) {
      this.vm.moveSelection(1);
      event.stopPropagation();
      return;
    }
    if (event.keyCode === KeyCode.KEYCODE_DPAD_UP) {
      this.vm.moveSelection(-1);
      event.stopPropagation();
      return;
    }

    if (event.keyCode === KeyCode.KEYCODE_ENTER || event.keyCode === KeyCode.KEYCODE_NUMPAD_ENTER) {
      if (ctrl) {
        this.vm.handoffToMain();
      } else if (this.vm.actionMenuOpen) {
        const actions = this.vm.getActiveActions();
        if (actions.length > 0) {
          const idx = Math.max(0, Math.min(this.vm.actionMenuIndex, actions.length - 1));
          this.vm.executeAction(this.getHostCtx(), actions[idx].key);
        }
      } else {
        this.vm.executeAction(this.getHostCtx(), 'open');
      }
      event.stopPropagation();
      return;
    }

    if (event.keyCode === KeyCode.KEYCODE_DEL && this.vm.query.length === 0 && this.vm.tokens.length > 0) {
      this.vm.popLastToken();
      event.stopPropagation();
      return;
    }

    if (ctrl) {
      if (event.keyCode === KeyCode.KEYCODE_K) {
        this.vm.toggleActionMenu();
        event.stopPropagation();
      } else if (event.keyCode === KeyCode.KEYCODE_P) {
        this.vm.executeAction(this.getHostCtx(), 'preview');
        event.stopPropagation();
      } else if (event.keyCode === KeyCode.KEYCODE_C) {
        if (shift) {
          this.vm.executeAction(this.getHostCtx(), 'copyPath');
          event.stopPropagation();
        } else if (this.vm.hits.length > 0) {
          this.vm.executeAction(this.getHostCtx(), 'copyFile');
          event.stopPropagation();
        }
      }
    }
  }

  build() {
    Stack({ alignContent: Alignment.BottomEnd }) {
      Column() {
        // 顶部单行毛玻璃搜索容器
        Row({ space: 10 }) {
          SymbolGlyph($r('sys.symbol.magnifyingglass'))
            .fontSize(20)
            .fontColor([AppColor.iconSecondary])

          if (this.vm.tokens.length > 0) {
            Row({ space: 6 }) {
              ForEach(this.vm.tokens, (tok: QueryToken) => {
                Row({ space: 4 }) {
                  Text(tok.label)
                    .fontSize(12)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(AppColor.textEmphasize)
                  SymbolGlyph($r('sys.symbol.xmark'))
                    .fontSize(10)
                    .fontColor([AppColor.iconSecondary])
                }
                .padding({ left: 8, right: 7, top: 4, bottom: 4 })
                .backgroundColor(AppColor.select)
                .borderRadius(AppRadius.pill)
                .onClick(() => {
                  this.vm.removeToken(tok.id);
                  this.focusInput();
                })
              }, (tok: QueryToken) => tok.id)
            }
          }

          TextInput({
            text: this.vm.query,
            placeholder: '搜索文件名，支持拼音、分词与模糊匹配',
            controller: this.inputController
          })
            .id(QUICK_INPUT_ID)
            .layoutWeight(1)
            .height(44)
            .fontSize(17)
            .fontColor(AppColor.textPrimary)
            .placeholderColor(AppColor.textTertiary)
            .backgroundColor(Color.Transparent)
            .caretColor(AppColor.brand)
            .onChange((val: string, previewText?: PreviewText) => {
              // 输入法组字态由 previewText 判定：组字期间 Enter/Esc/空格不触发打开、收起或胶囊提取
              this.vm.imeComposing = previewText !== undefined && previewText.value.length > 0;
              this.vm.onInputChange(val);
            })
            .onEditChange((isEditing: boolean) => {
              if (!isEditing) {
                this.vm.imeComposing = false;
              }
            })
            .onSubmit(() => {
              if (!this.vm.imeComposing && !this.vm.actionMenuOpen) {
                this.vm.executeAction(this.getHostCtx(), 'open');
              }
            })

          if (this.vm.hasInput()) {
            Stack() {
              SymbolGlyph($r('sys.symbol.xmark_circle_fill'))
                .fontSize(16)
                .fontColor([AppColor.textTertiary])
            }
            .width(28)
            .height(28)
            .borderRadius(14)
            .hoverEffect(HoverEffect.Highlight)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.92 })
            .onClick(() => {
              this.vm.resetToZero();
              this.focusInput();
            })
          }
        }
        .width('100%')
        .height(56)
        .padding({ left: 16, right: 16 })
        .alignItems(VerticalAlign.Center)

        // 零态极简留白提示（完整填满系统最小窗口高度，彻底消除下方裸露灰影）
        if (this.vm.visualPhase === 'zero') {
          Column() {
            Divider().strokeWidth(0.5).color(AppColor.divider)
            Column() {
              Text('输入文件名或拼音开始搜索，支持空格分词与模糊匹配')
                .fontSize(12)
                .fontColor(AppColor.textTertiary)
            }
            .width('100%')
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
          }
          .width('100%')
          .layoutWeight(1)
        }

        // 渐进展开区（零态完全隐藏）
        if (this.vm.visualPhase !== 'zero') {
          Column() {
            Divider().strokeWidth(0.5).color(AppColor.divider)

            // 极简类型快筛行
            Row({ space: 6 }) {
              ForEach(SCOPE_OPTIONS, (opt: ScopeOption) => {
                Text(opt.label)
                  .fontSize(12)
                  .fontWeight(this.vm.typeMask === opt.mask ? FontWeight.Medium : FontWeight.Normal)
                  .fontColor(this.vm.typeMask === opt.mask ? AppColor.textEmphasize : AppColor.textSecondary)
                  .padding({ left: 10, right: 10, top: 4, bottom: 4 })
                  .backgroundColor(this.vm.typeMask === opt.mask ? AppColor.rowSelected : Color.Transparent)
                  .borderRadius(AppRadius.pill)
                  .hoverEffect(HoverEffect.Highlight)
                  .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
                  .onClick(() => {
                    this.vm.selectScope(opt.mask);
                    this.focusInput();
                  })
              }, (opt: ScopeOption) => opt.label)

              Blank()

              if (this.vm.visualPhase === 'results') {
                Text(`共 ${this.vm.totalMatched} 项`)
                  .fontSize(11)
                  .fontColor(AppColor.textTertiary)
              }
            }
            .width('100%')
            .height(36)
            .padding({ left: 14, right: 16 })
            .alignItems(VerticalAlign.Center)

            if (this.vm.visualPhase === 'empty') {
              Column() {
                Text('未找到匹配文件')
                  .fontSize(13)
                  .fontColor(AppColor.textSecondary)
              }
              .width('100%')
              .layoutWeight(1)
              .justifyContent(FlexAlign.Center)
              .alignItems(HorizontalAlign.Center)
            } else {
              if (this.vm.isSimilarFallback) {
                Row() {
                  Text('未找到完全匹配，以下为相似结果')
                    .fontSize(11)
                    .fontColor(AppColor.textTertiary)
                }
                .width('100%')
                .height(26)
                .padding({ left: 16, right: 16 })
                .alignItems(VerticalAlign.Center)
              }

              Column({ space: 0 }) {
                ForEach(this.vm.hits, (item: SearchHit, idx: number) => {
                  QuickResultRow({
                    hit: item,
                    selected: this.vm.selectedIndex === idx,
                    onHoverSelect: () => {
                      this.vm.selectedIndex = idx;
                    },
                    onPrimaryOpen: () => {
                      this.vm.selectedIndex = idx;
                      this.vm.executeAction(this.getHostCtx(), 'open');
                    },
                    onContextAction: (target: SearchHit, actionKey: string) => {
                      this.vm.selectedIndex = idx;
                      this.vm.executeActionForItem(this.getHostCtx(), target, actionKey);
                    }
                  })
                }, (item: SearchHit) => item.path)
              }
              .width('100%')
              .layoutWeight(1)
              .padding({ left: 8, right: 8, top: 6, bottom: 6 })

              Divider().strokeWidth(0.5).color(AppColor.divider)

              // 底部极简提示与无损移交入口（始终稳稳吸底）
              Row({ space: 12 }) {
                Text('Enter 打开  ·  Ctrl+K 操作')
                  .fontSize(11)
                  .fontColor(AppColor.textTertiary)
                Blank()
                Text(`在主窗口查看全部 ${this.vm.totalMatched} 项`)
                  .fontSize(11.5)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(AppColor.textEmphasize)
                  .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                  .borderRadius(6)
                  .hoverEffect(HoverEffect.Highlight)
                  .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                  .onClick(() => {
                    this.vm.handoffToMain();
                  })
              }
              .width('100%')
              .height(34)
              .padding({ left: 16, right: 10 })
              .alignItems(VerticalAlign.Center)
            }
          }
          .width('100%')
          .layoutWeight(1)
          .transition(TransitionEffect.OPACITY.animation({ duration: 160, curve: Curve.EaseOut }))
        }
      }
      .width('100%')
      .height('100%')
      .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
      .borderRadius(16)
      .border({ width: 0.5, color: AppColor.cardBorder })
      .clip(true)

      // 次级动作浮层（Ctrl+K 或右键呼出）
      if (this.vm.actionMenuOpen) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor(Color.Transparent)
          .onClick(() => {
            this.vm.closeActionMenu();
          })

        QuickActionMenu({
          actions: this.vm.getActiveActions(),
          selectedIndex: this.vm.actionMenuIndex,
          onSelectIndex: (idx: number) => {
            this.vm.actionMenuIndex = idx;
          },
          onExecute: (actionKey: string) => {
            this.vm.executeAction(this.getHostCtx(), actionKey);
          },
          onClose: () => {
            this.vm.closeActionMenu();
          }
        })
          .margin({ right: 14, bottom: 42 })
          .transition(TransitionEffect.OPACITY.animation({ duration: 120, curve: Curve.EaseOut }))
      }

      // 轻量反馈 Toast（复制成功 / 已移入回收站）
      if (this.vm.toastText.length > 0) {
        Text(this.vm.toastText)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppColor.textPrimary)
          .padding({ left: 12, right: 12, top: 6, bottom: 6 })
          .backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
          .borderRadius(AppRadius.pill)
          .border({ width: 0.5, color: AppColor.cardBorder })
          .margin({ right: 16, bottom: 40 })
          .transition(TransitionEffect.OPACITY.animation({ duration: 120, curve: Curve.EaseOut }))
      }
    }
    .width('100%')
    .height('100%')
    .onKeyEvent((event: KeyEvent) => {
      this.handleKeyEvent(event);
    })
  }
}
