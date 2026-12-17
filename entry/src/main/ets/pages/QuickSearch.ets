import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { KeyCode } from '@kit.InputKit';
import { AdvancedDialogV2Button, AlertDialogV2 } from '@kit.ArkUI';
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
  private resultScroller: Scroller = new Scroller();
  private ctrlPressed: boolean = false;
  private shiftPressed: boolean = false;
  private deleteDialogId: number = -1;
  private deleteDialogItem: SearchHit | null = null;
  private deleteDialogToken: number = 0;
  private disposed: boolean = false;

  aboutToAppear(): void {
    this.disposed = false;
    this.vm.bindViewCallbacks(
      () => this.focusInput(),
      () => this.selectAllInput(),
      (item: SearchHit) => this.openDeleteConfirm(item),
      () => this.closeDeleteDialog()
    );
    QuickLauncherCoordinator.setQuickCallbacks(
      (decision: ReinvokeDecision) => {
        this.ctrlPressed = false;
        this.shiftPressed = false;
        // 若主窗在快搜隐藏期间应用了扫描范围/清空/撤权，快搜缓存的旧命中必须作废并按当前查询重跑。
        const cacheStale: boolean = QuickLauncherCoordinator.consumeQuickCacheStale();
        this.vm.onActivated(decision, cacheStale);
      },
      () => this.vm.hasInput()
    );
    this.focusInput();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.closeDeleteDialog();
    this.vm.cancelPendingDelete();
    QuickLauncherCoordinator.setQuickCallbacks(null, null);
    this.vm.destroy();
  }

  private getHostCtx(): common.UIAbilityContext | undefined {
    return this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
  }

  /** 小屏高度被夹紧时结果区可滚动：键盘/悬停选中项变化时把它滚入视口。 */
  @Monitor('vm.selectedIndex')
  onQuickSelectionChanged(): void {
    this.scrollSelectedIntoView();
  }

  /** 新一轮结果到达时回到列表顶部，避免沿用上一轮滚动偏移。 */
  @Monitor('vm.hits')
  onQuickHitsChanged(): void {
    try {
      this.resultScroller.scrollToIndex(0);
    } catch (_err) {
      // ignore scroll error before list layout
    }
    this.scrollSelectedIntoView();
  }

  private scrollSelectedIntoView(): void {
    if (this.vm.hits.length === 0) {
      return;
    }
    const idx: number = Math.max(0, Math.min(this.vm.selectedIndex, this.vm.hits.length - 1));
    try {
      this.resultScroller.scrollToIndex(idx, true, ScrollAlign.AUTO);
    } catch (_err) {
      // ignore scroll error
    }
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
    // 删除确认弹窗为模态 V2 弹窗，打开期间背景输入框不响应任何快捷键。
    if (this.vm.isDeleteConfirmOpen()) {
      return;
    }

    const ctrl = this.readModifier(event, 'Ctrl', this.ctrlPressed);
    const shift = this.readModifier(event, 'Shift', this.shiftPressed);
    const isEnter: boolean = event.keyCode === KeyCode.KEYCODE_ENTER ||
      event.keyCode === KeyCode.KEYCODE_NUMPAD_ENTER;
    const isEscape: boolean = event.keyCode === KeyCode.KEYCODE_ESCAPE;
    if ((isEnter || isEscape) && this.vm.isImeCommitGuardActive()) {
      // 输入法组字刚结束的同一 Enter/Esc：前者用于上屏、后者用于取消候选，不触发打开/动作/收起。
      return;
    }

    if (isEscape) {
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

    if (isEnter) {
      if (ctrl) {
        // Ctrl+Enter（及底部「在主窗口查看全部」）只依赖当前 query / tokens / typeMask，
        // 防抖或在途期间也必须可用：先登记提交抑制，再由 VM 作废在途查询并移交。
        this.vm.markSubmitHandled();
        this.vm.handoffToMain();
        event.stopPropagation();
        return;
      }
      if (this.vm.searchPending) {
        // 防抖/在途期间列表里可能还是旧命中：本次 Enter 既不执行动作也不登记（onSubmit 亦被 pending 拦截），
        // 待当前查询落定后再按即可命中新结果。
        event.stopPropagation();
        return;
      }
      // 任一 Enter 动作（打开 / 动作菜单 / 移交）都登记提交抑制，
      // 防止动作菜单先关闭后，紧随其后的 TextInput.onSubmit 再次执行“打开”。
      this.vm.markSubmitHandled();
      if (this.vm.actionMenuOpen) {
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

  // ---------------------------------------------------------------------------
  // P1-11 删除二次确认：所有删除入口（右键菜单 / Ctrl+K 动作菜单 / 动作菜单回车）
  // 都先到 ViewModel 的 requestDelete，再经此 V2 AlertDialogV2 确认，取消不做任何事。
  // ---------------------------------------------------------------------------

  private deleteDialogContent(): string {
    const item: SearchHit | null = this.deleteDialogItem;
    if (item === null) {
      return '';
    }
    const isFolder: boolean = (item.kind & KIND_FOLDER) !== 0;
    return isFolder
      ? `确定将文件夹「${item.name}」及其中的全部内容移至回收站吗？`
      : `确定将「${item.name}」移至回收站吗？`;
  }

  @Builder
  private buildDeleteDialog(): void {
    AlertDialogV2({
      primaryTitle: '移至回收站',
      content: this.deleteDialogContent(),
      primaryButton: new AdvancedDialogV2Button({
        content: '取消',
        action: () => {
          this.closeDeleteDialog();
          this.vm.cancelPendingDelete();
        }
      }),
      secondaryButton: new AdvancedDialogV2Button({
        content: '确认',
        role: ButtonRole.ERROR,
        action: () => {
          const target: SearchHit | null = this.deleteDialogItem;
          this.deleteDialogItem = null;
          // 先释放弹窗 hold 并执行删除，再关闭弹窗；onDidDisappear 的延迟取消此时为幂等空操作。
          // 携带当前确认目标，避免系统先回调 onDidDisappear 时丢失目标。
          this.vm.confirmPendingDelete(target);
          this.closeDeleteDialog();
        }
      })
    })
  }

  private openDeleteConfirm(item: SearchHit): void {
    if (this.disposed || this.deleteDialogId >= 0) {
      this.vm.cancelPendingDelete();
      return;
    }
    const token: number = ++this.deleteDialogToken;
    this.deleteDialogItem = item;
    this.getUIContext().getPromptAction().openCustomDialog({
      builder: () => {
        this.buildDeleteDialog();
      },
      isModal: true,
      autoCancel: true,
      backgroundBlurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
      onDidDisappear: () => {
        this.deleteDialogId = -1;
        // 延迟一拍判定：按钮 action 与 onDidDisappear 的先后顺序在不同 ArkUI 版本可能不同。
        // 确认/取消按钮路径会改变 token 或使确认态失效；只有遮罩/返回键等外部关闭才仍处于待确认态。
        setTimeout(() => {
          if (token === this.deleteDialogToken && this.deleteDialogId < 0 &&
            this.vm.isDeleteConfirmOpen()) {
            this.vm.cancelPendingDelete();
            this.deleteDialogItem = null;
          }
        }, 0);
      }
    }).then((dialogId: number) => {
      if (this.disposed || token !== this.deleteDialogToken || !this.vm.isDeleteConfirmOpen()) {
        try {
          this.getUIContext().getPromptAction().closeCustomDialog(dialogId);
        } catch (_err) {
          // ignore
        }
        return;
      }
      this.deleteDialogId = dialogId;
    }).catch((_err: BusinessError) => {
      this.deleteDialogId = -1;
      this.deleteDialogItem = null;
      this.deleteDialogToken += 1;
      this.vm.cancelPendingDelete();
      this.vm.showToast('无法打开删除确认框，请重试');
    });
  }

  private closeDeleteDialog(): void {
    this.deleteDialogToken += 1;
    this.deleteDialogItem = null;
    const dialogId: number = this.deleteDialogId;
    this.deleteDialogId = -1;
    if (dialogId >= 0) {
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(dialogId);
      } catch (_err) {
        // ignore if already closed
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
            placeholder: '搜索文件名，支持拼音、首字母与模糊匹配',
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
              // 输入法组字态由 previewText 判定：组字期间 Enter/Esc/空格不触发打开、收起或胶囊提取。
              const composing: boolean = previewText !== undefined && previewText.value.length > 0;
              if (this.vm.imeComposing && !composing) {
                // 记录组字上屏时刻：刚上屏的 Enter 用于选词，不能把同一事件当作 onSubmit 打开文件。
                this.vm.noteCompositionEnd();
              }
              this.vm.imeComposing = composing;
              this.vm.onInputChange(val);
            })
            .onEditChange((isEditing: boolean) => {
              if (!isEditing) {
                if (this.vm.imeComposing) {
                  this.vm.noteCompositionEnd();
                }
                this.vm.imeComposing = false;
              }
            })
            .onSubmit(() => {
              // 仅在页面根键未处理本次 Enter、动作菜单/删除确认框未打开、且不在 IME 上屏抑制窗内时打开。
              // Ctrl+Enter 是移交主窗语义：即使根键处理尚未到达，也不允许 onSubmit 降级为“打开”。
              // IME 仍在组字（previewText 尚未清空）时，Enter 属于候选上屏，绝不打开文件。
              if (this.vm.imeComposing) {
                return;
              }
              if (this.ctrlPressed) {
                return;
              }
              if (this.vm.shouldSuppressSubmit()) {
                return;
              }
              this.vm.executeAction(this.getHostCtx(), 'open');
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

        // 渐进下拉展开区（零态完全隐藏，输入搜索词后伴随柔和下拉淡入动效展开）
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
                // 作用域变化后的缓存重建/新查询在途时不误报“未找到”；落定后 pending=false 才显示空态文案。
                Text(this.vm.searchPending ? '正在搜索…' : '未找到匹配文件')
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

              // 结果区改为可滚动 List：当窗口高度被小屏上限（~72% 显示高度）夹紧时，
              // 7 条以上结果仍可完整滚动查看，不会溢出屏幕底部或被裁掉。
              List({ space: 0, scroller: this.resultScroller }) {
                ForEach(this.vm.hits, (item: SearchHit, idx: number) => {
                  ListItem() {
                    QuickResultRow({
                      hit: item,
                      selected: this.vm.selectedIndex === idx,
                      onHoverSelect: () => {
                        if (!this.vm.searchPending) {
                          this.vm.selectedIndex = idx;
                        }
                      },
                      onPrimaryOpen: () => {
                        if (this.vm.searchPending) {
                          return;
                        }
                        this.vm.selectedIndex = idx;
                        this.vm.executeAction(this.getHostCtx(), 'open');
                      },
                      onContextAction: (target: SearchHit, actionKey: string) => {
                        if (this.vm.searchPending) {
                          return;
                        }
                        this.vm.selectedIndex = idx;
                        this.vm.executeActionForItem(this.getHostCtx(), target, actionKey);
                      }
                    })
                  }
                }, (item: SearchHit) => item.path)
              }
              .width('100%')
              .layoutWeight(1)
              .padding({ left: 8, right: 8, top: 6, bottom: 6 })
              .scrollBar(BarState.Auto)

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
          .transition(
            TransitionEffect.asymmetric(
              TransitionEffect.OPACITY
                .combine(TransitionEffect.translate({ y: -8 }))
                .animation({ duration: 200, curve: Curve.Friction }),
              TransitionEffect.OPACITY
                .combine(TransitionEffect.translate({ y: -6 }))
                .animation({ duration: 140, curve: Curve.EaseIn })
            )
          )
        }
      }
      .width('100%')
      .height('100%')
      .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK, {
        policy: BlurStyleActivePolicy.ALWAYS_ACTIVE
      })
      .borderRadius(16)
      .border({ width: 0.6, color: AppColor.glassBorder })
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
