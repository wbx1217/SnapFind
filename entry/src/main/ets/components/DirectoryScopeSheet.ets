import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { DefaultExclude, EXCLUDE_GROUPS, ExcludeGroup } from '../common/constants/DefaultExcludes';
import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { TreeNode } from '../data/model/TreeNode';
import { asciiLowerCase } from '../domain/ExcludePolicy';
import { DirectoryTreeViewModel } from '../viewmodel/DirectoryTreeViewModel';
import { DirectoryTreeRootRow, DirectoryTreeRow } from './DirectoryTreeRow';

/** 面板宽度低于该值时改为上下单栏，避免 360~560vp 窄窗下双栏把目录名挤没。 */
const COMPACT_BREAKPOINT: number = 560;

/**
 * 右侧滑出式「索引范围」半模态面板：
 * - 两段式极简结构：顶栏（标题 + 计数 + 右上角「取消 / 保存」）+ 等高双栏内容区（无冗余叉号与底栏）；
 * - 统一温润底色（AppColor.surface），左右两大区块（「目录选择」与「排除规则」）不铺高亮底色，仅以柔和细边框划分层级；
 * - 右栏将「默认排除（依赖与包缓存）」与「自定义排除」收拢在同一「排除规则」大卡片内，内部以轻边框子块自然分隔，
 *   预设排除项采用紧凑流式胶囊（一排 3~5 个）。
 * - 响应式（P2-20）：自身约束 `maxWidth: 100%` 不超出窗口；实测宽度 < 560vp 时切为上下单栏。
 * - 保存态（P3-08）：`@Local saving` 驱动按钮 loading/禁用与取消反馈，不再静默忽略点击。
 */
@ComponentV2
export struct DirectoryScopeSheet {
  /** 首次授权自动打开时为 true，主按钮默认高亮方便一键确认开始扫描。 */
  @Param initialSetup: boolean = false;
  /** 面板期望宽度（由父级按窗口断点响应式计算；本组件仍会自行约束不超过可用宽度）。 */
  @Param sheetWidth: number = 720;
  /** 外部请求关闭信号（遮罩点击 / Esc 键自增），触发与取消按钮一致的未保存确认。 */
  @Param closeRequestToken: number = 0;
  @Event onClose: () => void = (): void => {};
  @Event onSaved: () => void = (): void => {};
  /** 确认撤销目录授权后的回调：由页面调用 SearchViewModel.revokeAuthorization()（清空授权/范围/索引）。 */
  @Event onRevoke: () => Promise<void> = async (): Promise<void> => {};

  @Local vm: DirectoryTreeViewModel = new DirectoryTreeViewModel();
  @Local hoveredGroupId: string = '';
  @Local hoveredExcludeName: string = '';
  @Local saving: boolean = false;
  /** 正在等待系统持久化权限撤销 / 本地记录清理完成；期间禁用保存、关闭与其它编辑操作。 */
  @Local revoking: boolean = false;
  /** 根节点 onAreaChange 实测宽度（vp），用于窄窗切单栏与顶栏精简。 */
  @Local measuredWidth: number = 0;
  private closeDialogOpen: boolean = false;
  private blockedDialogOpen: boolean = false;
  private revokeDialogOpen: boolean = false;
  private disposed: boolean = false;

  @Monitor('closeRequestToken')
  onExternalCloseRequest(): void {
    if (this.closeRequestToken > 0) {
      this.requestClose();
    }
  }

  aboutToAppear(): void {
    this.disposed = false;
    this.saving = false;
    this.revoking = false;
    this.revokeDialogOpen = false;
    this.vm.initialize(this.getUIContext().getHostContext() as common.UIAbilityContext);
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.vm.dispose();
  }

  private canSave(): boolean {
    return this.vm.ready && this.vm.hasAuthorizedRoot;
  }

  private canSaveHighlight(): boolean {
    return this.canSave() && (this.initialSetup || this.vm.dirty);
  }

  private isCompactLayout(): boolean {
    return this.measuredWidth > 0 && this.measuredWidth < COMPACT_BREAKPOINT;
  }

  private showToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 1600 });
    } catch (_err) {
      // ignore
    }
  }

  build() {
    Column() {
      // 1. 顶部标题与操作栏（取消 / 保存直接收敛在右上角，无叉号、无底栏）
      Row({ space: AppSpace.sm }) {
        SymbolGlyph($r('sys.symbol.folder'))
          .fontSize(17)
          .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
          .fontColor(['#D97706', '#F59E0B'])

        Text('索引范围')
          .fontSize(AppText.section)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColor.textPrimary)
          .maxLines(1)
          .flexShrink(0)

        if (this.vm.ready) {
          Row({ space: 5 }) {
            Text(this.vm.countLabel())
              .fontSize(11)
              .fontColor(AppColor.textSecondary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .flexShrink(1)
            if (this.vm.dirty) {
              Row()
                .width(5)
                .height(5)
                .borderRadius(2.5)
                .backgroundColor(AppColor.brand)
                .flexShrink(0)
              if (!this.isCompactLayout()) {
                Text('未保存')
                  .fontSize(11)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(AppColor.textEmphasize)
                  .maxLines(1)
              }
            }
          }
          .constraintSize({ maxWidth: this.isCompactLayout() ? 112 : 260 })
          .padding({ left: 8, right: 8, top: 2, bottom: 2 })
          .borderRadius(10)
          .backgroundColor(this.vm.dirty ? AppColor.select : AppColor.subtleSurface)
          .border({
            width: 0.5,
            color: this.vm.dirty ? AppColor.selectBorder : AppColor.cardBorder,
          })
        }

        Blank()

        // 取消：保存进行中禁用并给出反馈（不静默吞点击）
        Row() {
          Text('取消')
            .fontSize(AppText.caption)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColor.textSecondary)
        }
        .height(30)
        .padding({ left: 13, right: 13 })
        .borderRadius(9)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(AppColor.surface)
        .border({ width: 0.6, color: AppColor.cardBorder })
        .hoverEffect(this.saving || this.revoking ? HoverEffect.None : HoverEffect.Highlight)
        .opacity(this.saving || this.revoking ? 0.45 : 1)
        .enabled(!this.saving && !this.revoking)
        .flexShrink(0)
        .stateStyles({
          pressed: {
            .backgroundColor(AppColor.fill)
          },
        })
        .onClick(() => {
          this.requestClose();
        })

        // 保存 / 开始扫描：saving 为响应式 @Local，按钮显示「保存中…」并禁用防重入
        Row({ space: 5 }) {
          if (this.saving) {
            LoadingProgress()
              .width(11)
              .height(11)
              .color(this.canSaveHighlight() ? Color.White : AppColor.textSecondary)
          }
          Text(this.saving
            ? '保存中…'
            : (this.initialSetup && this.vm.checkedCount > 0 ? '开始扫描' : '保存'))
            .fontSize(AppText.caption)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.canSaveHighlight() ? Color.White : AppColor.textTertiary)
        }
        .height(30)
        .padding({ left: 14, right: 14 })
        .borderRadius(9)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(this.canSaveHighlight() ? Color.Transparent : AppColor.subtleSurface)
        .linearGradient(this.canSaveHighlight() ? {
          direction: GradientDirection.Bottom,
          colors: [['#3B82F6', 0.0], ['#2563EB', 1.0]],
        } : undefined)
        .border({
          width: this.canSaveHighlight() ? 0 : 0.6,
          color: AppColor.cardBorder,
        })
        .shadow(this.canSaveHighlight() ? {
          radius: 6,
          color: 'rgba(37, 99, 235, 0.14)',
          offsetY: 2,
        } : undefined)
        .opacity(this.saving || this.revoking ? 0.78 : (this.canSave() ? 1.0 : 0.55))
        .enabled(this.canSave() && !this.saving && !this.revoking)
        .hoverEffect(this.canSaveHighlight() && !this.saving && !this.revoking ? HoverEffect.Highlight : HoverEffect.None)
        .flexShrink(0)
        .onClick(() => {
          this.onSaveAndClose();
        })
      }
      .width('100%')
      .height(54)
      .padding({ left: AppSpace.lg, right: AppSpace.lg })
      .border({ width: { bottom: 0.5 }, color: { bottom: AppColor.cardBorder } })

      // 3. 撤销授权入口：低存在感的右对齐文字操作，仅已授权时显示；窄窗单栏下同样只占一行。
      if (this.vm.hasAuthorizedRoot) {
        Row() {
          Blank()
          Row({ space: 4 }) {
            SymbolGlyph($r('sys.symbol.xmark_circle_fill'))
              .fontSize(11)
              .fontColor([AppColor.textTertiary])
            Text(this.revoking ? '正在撤销…' : '撤销目录授权')
              .fontSize(11)
              .fontColor(AppColor.textTertiary)
              .maxLines(1)
              .flexShrink(0)
          }
          .height(24)
          .padding({ left: 7, right: 7 })
          .borderRadius(6)
          .opacity(this.saving || this.revoking ? 0.4 : 1)
          .enabled(!this.saving && !this.revoking)
          .hoverEffect(this.saving || this.revoking ? HoverEffect.None : HoverEffect.Highlight)
          .stateStyles({
            pressed: {
              .backgroundColor(AppColor.hover)
            },
          })
          .onClick(() => {
            this.confirmRevoke();
          })
        }
        .width('100%')
        .height(28)
        .padding({ left: AppSpace.lg, right: AppSpace.lg })
        .alignItems(VerticalAlign.Center)
      }

      // 顶层状态提示条（保存失败、名单校验失败、授权缺失、单层目录截断等始终可见，不会被右侧滚动折叠）
      if (this.vm.message.length > 0) {
        Row({ space: AppSpace.xs }) {
          SymbolGlyph($r('sys.symbol.info_circle'))
            .fontSize(13)
            .fontColor([AppColor.warning])
          Text(this.vm.message)
            .fontSize(12)
            .fontColor(AppColor.warning)
            .layoutWeight(1)
            .maxLines(3)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')
        .padding({ left: AppSpace.lg, right: AppSpace.lg, top: 8, bottom: 8 })
        .backgroundColor(AppColor.subtleSurface)
        .border({ width: { bottom: 0.5 }, color: { bottom: AppColor.cardBorder } })
      }

      // 2. 主体：默认等高双栏；窄窗（< 560vp）自动切上下单栏
      if (this.isCompactLayout()) {
        Column({ space: AppSpace.md }) {
          Column() {
            this.treePane()
          }
          .width('100%')
          .layoutWeight(3)

          Column() {
            this.excludePane()
          }
          .width('100%')
          .layoutWeight(2)
        }
        .width('100%')
        .layoutWeight(1)
        .padding(AppSpace.md)
      } else {
        Row({ space: AppSpace.md }) {
          Column() {
            this.treePane()
          }
          .layoutWeight(11)
          .height('100%')

          Column() {
            this.excludePane()
          }
          .layoutWeight(9)
          .height('100%')
        }
        .width('100%')
        .layoutWeight(1)
        .padding(AppSpace.md)
      }
    }
    .width(this.sheetWidth)
    .constraintSize({ maxWidth: '100%' })
    .height('100%')
    .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK, {
      policy: BlurStyleActivePolicy.ALWAYS_ACTIVE,
    })
    .borderRadius(16)
    .border({ width: 0.6, color: AppColor.glassBorder })
    .shadow({
      radius: 28,
      color: AppColor.sheetShadow,
      offsetX: -4,
      offsetY: 4,
    })
    .clip(true)
    .onAreaChange((_oldVal: Area, newVal: Area) => {
      const w: number = Number(newVal.width);
      if (w > 0 && Math.abs(w - this.measuredWidth) >= 1) {
        this.measuredWidth = w;
      }
    })
  }

  /** 左栏：目录选择（独立 @Builder 便于窄窗单栏复用）。 */
  @Builder
  private treePane() {
    Column() {
      Row() {
        Text('目录选择')
          .fontSize(AppText.caption)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppColor.textSecondary)
        Blank()
        Text('点目录展开 · 勾选纳入')
          .fontSize(11)
          .fontColor(AppColor.textTertiary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .height(38)
      .padding({ left: AppSpace.md, right: AppSpace.md })

      Divider()
        .strokeWidth(0.5)
        .color(AppColor.cardBorder)

      if (!this.vm.ready) {
        Column({ space: AppSpace.sm }) {
          LoadingProgress()
            .width(18)
            .height(18)
            .color(AppColor.textTertiary)
          Text('正在读取目录…')
            .fontSize(AppText.caption)
            .fontColor(AppColor.textTertiary)
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        // 子目录读取失败提示条：明确失败原因（不是空目录）并提供重试入口（P2-35）
        if (this.vm.loadErrorText.length > 0) {
          Row({ space: AppSpace.xs }) {
            SymbolGlyph($r('sys.symbol.info_circle'))
              .fontSize(12)
              .fontColor([AppColor.warning])
            Text(this.vm.loadErrorText)
              .fontSize(11)
              .fontColor(AppColor.warning)
              .layoutWeight(1)
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text('重试')
              .fontSize(11)
              .fontWeight(FontWeight.Medium)
              .fontColor(AppColor.textEmphasize)
              .padding({ left: 7, right: 7, top: 3, bottom: 3 })
              .borderRadius(6)
              .backgroundColor(AppColor.surface)
              .border({ width: 0.6, color: AppColor.cardBorder })
              .flexShrink(0)
              .onClick(() => {
                this.vm.retryLoad();
              })
          }
          .width('100%')
          .padding({ left: AppSpace.md, right: AppSpace.md, top: 6, bottom: 6 })
          .backgroundColor(AppColor.surface)
          .border({ width: { bottom: 0.5 }, color: { bottom: AppColor.cardBorder } })
        }

        List() {
          Repeat<TreeNode>(this.vm.visible)
            .each((ri: RepeatItem<TreeNode>) => {
              ListItem() {
                DirectoryTreeRow({
                  node: ri.item,
                  loading: this.vm.isNodeLoading(ri.item.path),
                  loadFailed: this.vm.loadErrorPath === ri.item.path,
                  onExpandNode: (target: TreeNode) => {
                    this.vm.onExpand(target);
                  },
                  onCheckboxNode: (target: TreeNode) => {
                    this.onCheckboxClick(target);
                  },
                })
              }
            })
            .template('root', (ri: RepeatItem<TreeNode>) => {
              ListItem() {
                DirectoryTreeRootRow({ name: ri.item.name })
              }
            })
            .templateId((node: TreeNode): string => node.depth === 0 ? 'root' : 'branch')
            .key((node: TreeNode): string => node.path)
            .virtualScroll()
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ top: AppSpace.xs, bottom: AppSpace.sm })
        .scrollBar(BarState.Auto)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(AppColor.subtleSurface)
    .borderRadius(AppRadius.card)
    .border({ width: 0.6, color: AppColor.cardBorder })
    .clip(true)
  }

  /** 右栏：排除规则大卡片（收拢「默认排除」与「自定义排除」，内部用细边框区分）。 */
  @Builder
  private excludePane() {
    Column() {
      Row() {
        Text('排除规则')
          .fontSize(AppText.caption)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppColor.textSecondary)
        Blank()
        Text(`生效 ${this.vm.effectiveCount} 项`)
          .fontSize(11)
          .fontColor(AppColor.textTertiary)
          .maxLines(1)
      }
      .width('100%')
      .height(38)
      .padding({ left: AppSpace.md, right: AppSpace.md })

      Divider()
        .strokeWidth(0.5)
        .color(AppColor.cardBorder)

      Scroll() {
        Column() {
          // 默认排除项分组（如「依赖与包缓存」）
          ForEach(EXCLUDE_GROUPS, (group: ExcludeGroup) => {
            this.excludeGroupBlock(group)
          }, (group: ExcludeGroup) => group.id)

          Divider()
            .strokeWidth(0.5)
            .color(AppColor.cardBorder)
            .margin({ left: AppSpace.md, right: AppSpace.md })

          // 自定义排除
          this.customExcludeBlock()
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .layoutWeight(1)
      .align(Alignment.Top)
      .scrollBar(BarState.Auto)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(AppColor.subtleSurface)
    .borderRadius(AppRadius.card)
    .border({ width: 0.6, color: AppColor.cardBorder })
    .clip(true)
  }

  /** 请求关闭：保存中先给明确反馈并拒绝；无改动直接收起，有未保存改动时二次确认。 */
  private requestClose(): void {
    if (this.disposed || this.revokeDialogOpen) {
      return;
    }
    if (this.revoking) {
      this.showToast('正在撤销目录授权，请稍候…');
      return;
    }
    if (this.saving) {
      this.showToast('正在保存，请稍候…');
      return;
    }
    if (!this.vm.dirty) {
      this.onClose();
      return;
    }
    if (this.closeDialogOpen || this.blockedDialogOpen) {
      return;
    }
    this.closeDialogOpen = true;
    this.getUIContext().getPromptAction().showDialog({
      title: '放弃未保存的修改？',
      message: '本次在目录范围和排除规则上的改动不会生效，原有索引保持不变。',
      buttons: [
        { text: '继续编辑', color: AppColor.textSecondary },
        { text: '放弃修改', color: AppColor.alert },
      ],
    }).then((result: promptAction.ShowDialogSuccessResponse) => {
      this.closeDialogOpen = false;
      if (!this.disposed && result.index === 1) {
        this.onClose();
      }
    }).catch(() => {
      this.closeDialogOpen = false;
    });
  }

  /**
   * 撤销目录授权二次确认（P2-33 后续入口）。
   * 只在已授权且没有其它对话框/保存进行中时弹出；确认后先调用 onRevoke（页面执行
   * SearchViewModel.revokeAuthorization() → ScanRootManager.revoke()，清空本地授权记录、
   * 持久化权限、索引范围与引擎结果），随后 onClose 收起抽屉；取消不做任何事。
   */
  private confirmRevoke(): void {
    if (this.disposed) {
      return;
    }
    if (this.saving) {
      this.showToast('正在保存，请稍候…');
      return;
    }
    if (!this.vm.hasAuthorizedRoot || this.revokeDialogOpen || this.closeDialogOpen
      || this.blockedDialogOpen || this.saving || this.revoking) {
      return;
    }
    this.revokeDialogOpen = true;
    this.getUIContext().getPromptAction().showDialog({
      title: '撤销目录授权？',
      message: '将清空索引范围与本地授权记录，已索引的文件将不再可搜；之后可随时重新授权个人目录。',
      buttons: [
        { text: '取消', color: AppColor.textSecondary },
        { text: '撤销', color: AppColor.alert },
      ],
    }).then((result: promptAction.ShowDialogSuccessResponse) => {
      this.revokeDialogOpen = false;
      if (this.disposed || result.index !== 1) {
        return;
      }
      if (this.revoking) {
        this.showToast('正在撤销目录授权，请稍候…');
        return;
      }
      if (this.saving) {
        this.showToast('正在保存，请稍候…');
        return;
      }
      this.executeRevoke();
    }).catch(() => {
      this.revokeDialogOpen = false;
    });
  }

  /**
   * 真正等待撤销完成后再关闭抽屉：避免系统权限/本地记录还在异步清理时，
   * 抽屉先消失、旧结果短暂可见或用户立刻重新操作造成竞态。
   */
  private async executeRevoke(): Promise<void> {
    if (this.disposed || this.revoking) {
      return;
    }
    this.revoking = true;
    try {
      await this.onRevoke();
    } catch (_err) {
      this.showToast('撤销目录授权失败，请稍后重试');
    } finally {
      this.revoking = false;
    }
    if (!this.disposed) {
      this.onClose();
    }
  }

  /** 提交保存并通知主界面刷新索引范围（防初始化前误点、未授权态误存与双击重入）。 */
  private async onSaveAndClose(): Promise<void> {
    if (!this.canSave() || this.saving || this.closeDialogOpen || this.blockedDialogOpen
      || this.revokeDialogOpen || this.revoking || this.disposed) {
      return;
    }
    if (!this.vm.dirty && !this.initialSetup) {
      this.onClose();
      return;
    }
    this.saving = true;
    try {
      const ok: boolean = await this.vm.save();
      if (ok && !this.disposed) {
        this.onSaved();
        this.onClose();
      }
      // 保存失败（含排除名单校验失败）：vm.message 已给出原因，页面保持打开、编辑不丢失，按钮恢复可点。
    } finally {
      if (!this.disposed) {
        this.saving = false;
      }
    }
  }

  // —— 左栏：目录树勾选交互 ——

  private onCheckboxClick(node: TreeNode): void {
    if (node.depth === 0) {
      return;
    }
    if (!node.blocked) {
      this.vm.onToggle(node);
      return;
    }
    const blockingName: string = this.vm.blockingNameOf(node);
    const byAncestor: boolean = asciiLowerCase(blockingName) !== asciiLowerCase(node.name);
    if (this.vm.isBlockedBySystem(blockingName)) {
      try {
        this.getUIContext().getPromptAction().showToast({
          message: byAncestor
            ? `上层目录「${blockingName}」为系统托管目录，默认自动排除`
            : `「${blockingName}」为系统托管目录，默认自动排除`,
          duration: 1800,
        });
      } catch (_err) {
        // ignore
      }
      return;
    }
    if (this.blockedDialogOpen || this.closeDialogOpen || this.revokeDialogOpen || this.saving
      || this.revoking || this.disposed) {
      return;
    }
    this.blockedDialogOpen = true;
    const source: string = this.vm.isBlockedByDefault(blockingName) ? '默认排除项' : '自定义排除名单';
    const message: string = byAncestor
      ? `上层目录「${blockingName}」因${source}被跳过，其下目录均不会进入索引。关闭该排除后，即可将其纳入范围。`
      : `「${blockingName}」因${source}被跳过，不会进入索引。关闭该排除后，它会随已选范围一起被索引。`;
    this.getUIContext().getPromptAction().showDialog({
      title: '该目录当前被排除',
      message: message,
      buttons: [
        { text: '保持排除', color: AppColor.textSecondary },
        { text: '关闭排除并纳入', color: AppColor.textEmphasize },
      ],
    }).then((result: promptAction.ShowDialogSuccessResponse) => {
      this.blockedDialogOpen = false;
      if (!this.disposed && result.index === 1) {
        this.vm.includeBlockedDirectory(node);
      }
    }).catch(() => {
      this.blockedDialogOpen = false;
    });
  }

  // —— 右栏内部子块：预设排除 & 自定义排除（同卡内以轻边框区分） ——

  @Builder
  private excludeGroupBlock(group: ExcludeGroup) {
    Column() {
      Row({ space: AppSpace.xs }) {
        Text(group.label)
          .fontSize(AppText.caption)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppColor.textPrimary)
          .layoutWeight(1)

        Text(`${this.vm.groupEnabledCount(group.id)}/${this.vm.itemsInGroup(group.id).length}`)
          .fontSize(11)
          .fontColor(AppColor.textTertiary)

        SymbolGlyph($r('sys.symbol.chevron_right'))
          .fontSize(11)
          .fontColor([AppColor.iconSecondary])
          .rotate({ angle: this.vm.isGroupExpanded(group.id) ? 90 : 0 })
          .animation({ duration: 160, curve: Curve.EaseInOut })
      }
      .width('100%')
      .height(38)
      .padding({ left: AppSpace.md, right: AppSpace.md })
      .backgroundColor(this.hoveredGroupId === group.id ? AppColor.hover : Color.Transparent)
      .onHover((isHover: boolean) => {
        if (isHover) {
          this.hoveredGroupId = group.id;
        } else if (this.hoveredGroupId === group.id) {
          this.hoveredGroupId = '';
        }
      })
      .onClick(() => {
        this.vm.toggleGroup(group.id);
      })

      if (this.vm.isGroupExpanded(group.id)) {
        Column({ space: AppSpace.sm }) {
          Text(`${group.hint}；关闭某项后同名目录将重新参与索引。`)
            .fontSize(11)
            .fontColor(AppColor.textTertiary)
            .width('100%')

          Flex({ wrap: FlexWrap.Wrap }) {
            ForEach(this.vm.itemsInGroup(group.id), (item: DefaultExclude) => {
              this.excludeChip(item)
            }, (item: DefaultExclude) => `${group.id}|${item.name}`)
          }
          .width('100%')
        }
        .width('100%')
        .padding({ left: AppSpace.md, right: AppSpace.md, top: 2, bottom: AppSpace.md })
      }
    }
    .width('100%')
  }

  @Builder
  private excludeChip(item: DefaultExclude) {
    Row({ space: 4 }) {
      if (this.vm.isDefaultEnabled(item.name)) {
        SymbolGlyph($r('sys.symbol.checkmark'))
          .fontSize(9)
          .fontColor([AppColor.textEmphasize])
      }
      Text(item.name)
        .fontSize(11)
        .fontWeight(this.vm.isDefaultEnabled(item.name) ? FontWeight.Medium : FontWeight.Regular)
        .fontColor(this.vm.isDefaultEnabled(item.name) ? AppColor.textEmphasize : AppColor.textSecondary)
    }
    .height(25)
    .padding({ left: 8, right: 8 })
    .margin({ right: 6, bottom: 6 })
    .borderRadius(12)
    .backgroundColor(
      this.vm.isDefaultEnabled(item.name)
        ? AppColor.select
        : (this.hoveredExcludeName === item.name ? AppColor.hover : Color.Transparent)
    )
    .border({
      width: 0.6,
      color: this.vm.isDefaultEnabled(item.name) ? AppColor.selectBorder : AppColor.cardBorder,
    })
    .onHover((isHover: boolean) => {
      if (isHover) {
        this.hoveredExcludeName = item.name;
      } else if (this.hoveredExcludeName === item.name) {
        this.hoveredExcludeName = '';
      }
    })
    .onClick(() => {
      this.vm.toggleDefault(item.name, !this.vm.isDefaultEnabled(item.name));
    })
  }

  @Builder
  private customExcludeBlock() {
    Column({ space: AppSpace.sm }) {
      Row() {
        Text('自定义排除')
          .fontSize(AppText.caption)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppColor.textPrimary)
        Blank()
        if (this.vm.customExcludeNames.length > 0) {
          Text(`${this.vm.customExcludeNames.length} 项`)
            .fontSize(11)
            .fontColor(AppColor.textTertiary)
            .maxLines(1)
        }
      }
      .width('100%')

      Row({ space: AppSpace.xs }) {
        TextInput({ text: this.vm.newExcludeName, placeholder: '目录名（精确匹配、忽略大小写）' })
          .layoutWeight(1)
          .height(32)
          .fontSize(AppText.caption)
          .backgroundColor(AppColor.surface)
          .borderRadius(8)
          .border({ width: 0.6, color: AppColor.cardBorder })
          .padding({ left: AppSpace.sm, right: AppSpace.sm })
          .placeholderColor(AppColor.textTertiary)
          .placeholderFont({ size: AppText.caption })
          .copyOption(CopyOptions.LocalDevice)
          .onChange((value: string) => {
            this.vm.onNewExcludeNameChanged(value);
          })
          .onSubmit(() => {
            this.vm.addCustomName();
          })

        Stack() {
          SymbolGlyph($r('sys.symbol.plus'))
            .fontSize(14)
            .fontColor([AppColor.textEmphasize])
        }
        .width(32)
        .height(32)
        .borderRadius(8)
        .backgroundColor(AppColor.surface)
        .border({ width: 0.6, color: AppColor.cardBorder })
        .hoverEffect(HoverEffect.Highlight)
        .onClick(() => {
          this.vm.addCustomName();
        })
      }
      .width('100%')

      if (this.vm.customExcludeError.length > 0) {
        Text(this.vm.customExcludeError)
          .fontSize(11)
          .fontColor(AppColor.warning)
          .width('100%')
          .maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }

      if (this.vm.customExcludeNames.length > 0) {
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(this.vm.customExcludeNames, (name: string) => {
            Row({ space: 5 }) {
              Text(name)
                .fontSize(11)
                .fontColor(AppColor.textPrimary)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .constraintSize({ maxWidth: 180 })
              SymbolGlyph($r('sys.symbol.xmark'))
                .fontSize(9)
                .fontColor([AppColor.textTertiary])
            }
            .height(25)
            .padding({ left: 8, right: 7 })
            .margin({ top: 2, right: 6, bottom: 4 })
            .backgroundColor(AppColor.surface)
            .borderRadius(12)
            .border({ width: 0.6, color: AppColor.cardBorder })
            .hoverEffect(HoverEffect.Highlight)
            .onClick(() => {
              this.vm.removeCustomName(name);
            })
          }, (name: string) => `custom|${name}`)
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding(AppSpace.md)
  }
}
