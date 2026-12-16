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

    if (event.keyCode === KeyCode.KEYCODE_ESCAPE) {
      if (this.vm.actionMenuOpen) {
        this.vm.closeActionMenu();
      } else {
        QuickLauncherCoordinator.hideQuickSearch('escape');
      }
      return;
    }

    if (event.keyCode === KeyCode.KEYCODE_DPAD_DOWN) {
      this.vm.moveSelection(1);
      return;
    }
    if (event.keyCode === KeyCode.KEYCODE_DPAD_UP) {
      this.vm.moveSelection(-1);
      return;
    }

    if (event.keyCode === KeyCode.KEYCODE_ENTER || event.keyCode === KeyCode.KEYCODE_NUMPAD_ENTER) {
      if (this.ctrlPressed) {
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
      return;
    }

    if (event.keyCode === KeyCode.KEYCODE_DEL && this.vm.query.length === 0 && this.vm.tokens.length > 0) {
      this.vm.popLastToken();
      return;
    }

    if (this.ctrlPressed) {
      if (event.keyCode === KeyCode.KEYCODE_K) {
        this.vm.toggleActionMenu();
      } else if (event.keyCode === KeyCode.KEYCODE_P) {
        this.vm.executeAction(this.getHostCtx(), 'preview');
      } else if (event.keyCode === KeyCode.KEYCODE_C) {
        if (this.shiftPressed) {
          this.vm.executeAction(this.getHostCtx(), 'copyPath');
        } else if (this.vm.hits.length > 0) {
          this.vm.executeAction(this.getHostCtx(), 'copyFile');
        }
      }
    }
  }

  build() {
    Stack({ alignContent: Alignment.BottomEnd }) {
      Column() {
        // 顶部单行毛玻璃搜索容器（零态唯一可见区域）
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
                })
              }, (tok: QueryToken) => tok.id)
            }
          }

          TextInput({
            text: this.vm.query,
            placeholder: '搜索文件、拼音或 ext:pdf…',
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
            .onChange((val: string) => {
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
            SymbolGlyph($r('sys.symbol.xmark_circle_fill'))
              .fontSize(16)
              .fontColor([AppColor.textTertiary])
              .onClick(() => {
                this.vm.resetToZero();
                this.focusInput();
              })
          }
        }
        .width('100%')
        .height(60)
        .padding({ left: 18, right: 16 })
        .alignItems(VerticalAlign.Center)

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
                  .onClick(() => {
                    this.vm.selectScope(opt.mask);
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
              .height(68)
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
                    onOpenActions: () => {
                      this.vm.selectedIndex = idx;
                      this.vm.openActionMenu();
                    }
                  })
                }, (item: SearchHit) => item.path)
              }
              .width('100%')
              .padding({ left: 8, right: 8, top: 6, bottom: 6 })

              Divider().strokeWidth(0.5).color(AppColor.divider)

              // 底部极简提示与无损移交入口
              Row({ space: 12 }) {
                Text('Enter 打开  ·  Ctrl+K 操作')
                  .fontSize(11)
                  .fontColor(AppColor.textTertiary)
                Blank()
                Text(`在主窗口查看全部 ${this.vm.totalMatched} 项`)
                  .fontSize(11.5)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(AppColor.textEmphasize)
                  .onClick(() => {
                    this.vm.handoffToMain();
                  })
              }
              .width('100%')
              .height(34)
              .padding({ left: 16, right: 16 })
              .alignItems(VerticalAlign.Center)
            }
          }
          .width('100%')
          .transition(TransitionEffect.OPACITY.animation({ duration: 160, curve: Curve.EaseOut }))
        }
      }
      .width('100%')
      .height('100%')
      .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
      .borderRadius(16)
      .border({ width: 0.5, color: AppColor.cardBorder })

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
