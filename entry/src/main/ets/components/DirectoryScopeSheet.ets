import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { DefaultExclude, EXCLUDE_GROUPS, ExcludeGroup } from '../common/constants/DefaultExcludes';
import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { TreeNode } from '../data/model/TreeNode';
import {
  DirectoryTreeViewModel, STATE_CHECKED, STATE_PARTIAL,
} from '../viewmodel/DirectoryTreeViewModel';

/**
 * 右侧滑出式「索引范围」半模态面板：
 * - 两段式极简结构：顶栏（标题 + 计数 + 右上角「取消 / 保存」）+ 等高双栏内容区（无冗余叉号与底栏）；
 * - 统一温润底色（AppColor.surface），左右两大区块（「目录选择」与「排除规则」）不铺高亮底色，仅以柔和细边框划分层级；
 * - 右栏将「默认排除（依赖与包缓存）」与「自定义排除」收拢在同一「排除规则」大卡片内，内部以轻边框子块自然分隔，
 *   预设排除项采用紧凑流式胶囊（一排 3~5 个）。
 */
@ComponentV2
export struct DirectoryScopeSheet {
  /** 首次授权自动打开时为 true，主按钮默认高亮方便一键确认开始扫描。 */
  @Param initialSetup: boolean = false;
  /** 面板宽度（由父级按窗口断点响应式计算）。 */
  @Param sheetWidth: number = 720;
  /** 外部请求关闭信号（遮罩点击 / Esc 键自增），触发与取消按钮一致的未保存确认。 */
  @Param closeRequestToken: number = 0;
  @Event onClose: () => void = (): void => {};
  @Event onSaved: () => void = (): void => {};

  @Local vm: DirectoryTreeViewModel = new DirectoryTreeViewModel();
  @Local hoveredTreePath: string = '';
  @Local hoveredGroupId: string = '';
  @Local hoveredExcludeName: string = '';
  private closeDialogOpen: boolean = false;
  private blockedDialogOpen: boolean = false;
  private saving: boolean = false;
  private disposed: boolean = false;

  @Monitor('closeRequestToken')
  onExternalCloseRequest(): void {
    if (this.closeRequestToken > 0) {
      this.requestClose();
    }
  }

  aboutToAppear(): void {
    this.disposed = false;
    this.vm.initialize(this.getUIContext().getHostContext() as common.UIAbilityContext);
  }

  aboutToDisappear(): void {
    this.disposed = true;
  }

  private canSave(): boolean {
    return this.vm.ready && this.vm.hasAuthorizedRoot;
  }

  private canSaveHighlight(): boolean {
    return this.canSave() && (this.initialSetup || this.vm.dirty);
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

        if (this.vm.ready) {
          Row({ space: 5 }) {
            Text(this.vm.countLabel())
              .fontSize(11)
              .fontColor(AppColor.textSecondary)
            if (this.vm.dirty) {
              Row()
                .width(5)
                .height(5)
                .borderRadius(2.5)
                .backgroundColor(AppColor.brand)
              Text('未保存')
                .fontSize(11)
                .fontWeight(FontWeight.Medium)
                .fontColor(AppColor.textEmphasize)
            }
          }
          .padding({ left: 8, right: 8, top: 2, bottom: 2 })
          .borderRadius(10)
          .backgroundColor(this.vm.dirty ? AppColor.select : AppColor.subtleSurface)
          .border({
            width: 0.5,
            color: this.vm.dirty ? AppColor.selectBorder : AppColor.cardBorder,
          })
        }

        Blank()

        // 取消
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
        .hoverEffect(HoverEffect.Highlight)
        .stateStyles({
          pressed: {
            .backgroundColor(AppColor.fill)
          },
        })
        .onClick(() => {
          this.requestClose();
        })

        // 保存 / 开始扫描
        Row() {
          Text(this.initialSetup ? '开始扫描' : '保存')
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
        .opacity(this.canSave() ? 1.0 : 0.55)
        .enabled(this.canSave())
        .hoverEffect(this.canSaveHighlight() ? HoverEffect.Highlight : HoverEffect.None)
        .onClick(() => {
          this.onSaveAndClose();
        })
      }
      .width('100%')
      .height(54)
      .padding({ left: AppSpace.lg, right: AppSpace.lg })
      .border({ width: { bottom: 0.5 }, color: { bottom: AppColor.cardBorder } })

      // 顶层状态提示条（保存失败、授权缺失、单层目录截断等始终可见，不会被右侧滚动折叠）
      if (this.vm.message.length > 0) {
        Row({ space: AppSpace.xs }) {
          SymbolGlyph($r('sys.symbol.info_circle'))
            .fontSize(13)
            .fontColor([AppColor.warning])
          Text(this.vm.message)
            .fontSize(12)
            .fontColor(AppColor.warning)
            .layoutWeight(1)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')
        .padding({ left: AppSpace.lg, right: AppSpace.lg, top: 8, bottom: 8 })
        .backgroundColor(AppColor.subtleSurface)
        .border({ width: { bottom: 0.5 }, color: { bottom: AppColor.cardBorder } })
      }

      // 2. 主体等高双栏：统一极轻通透底，仅以柔和细边框分隔「目录选择」与「排除规则」
      Row({ space: AppSpace.md }) {
        // 左栏：目录选择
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
          }
          .width('100%')
          .height(38)
          .padding({ left: AppSpace.md, right: AppSpace.md })

          Divider()
            .strokeWidth(0.5)
            .color(AppColor.cardBorder)

          if (!this.vm.ready) {
            Column() {
              Text('正在读取目录…')
                .fontSize(AppText.caption)
                .fontColor(AppColor.textTertiary)
            }
            .width('100%')
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
          } else {
            List() {
              Repeat<TreeNode>(this.vm.visible)
                .each((ri: RepeatItem<TreeNode>) => {
                  ListItem() {
                    this.treeRow(ri.item)
                  }
                })
                .key((node: TreeNode): string => node.path)
                .virtualScroll()
            }
            .width('100%')
            .layoutWeight(1)
            .padding({ top: AppSpace.xs, bottom: AppSpace.sm })
            .scrollBar(BarState.Auto)
          }
        }
        .layoutWeight(11)
        .height('100%')
        .backgroundColor(AppColor.subtleSurface)
        .borderRadius(AppRadius.card)
        .border({ width: 0.6, color: AppColor.cardBorder })
        .clip(true)

        // 右栏：排除规则大卡片（收拢「默认排除」与「自定义排除」，内部用细边框区分）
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
        .layoutWeight(9)
        .height('100%')
        .backgroundColor(AppColor.subtleSurface)
        .borderRadius(AppRadius.card)
        .border({ width: 0.6, color: AppColor.cardBorder })
        .clip(true)
      }
      .width('100%')
      .layoutWeight(1)
      .padding(AppSpace.md)
    }
    .width(this.sheetWidth)
    .height('100%')
    .backgroundColor(AppColor.surface)
    .borderRadius(16)
    .border({ width: 0.6, color: AppColor.cardBorder })
    .shadow({
      radius: 24,
      color: AppColor.sheetShadow,
      offsetX: -4,
      offsetY: 4,
    })
    .clip(true)
  }

  /** 请求关闭：无改动直接收起，有未保存改动时先二次确认（防重复弹窗与保存期并发关闭）。 */
  private requestClose(): void {
    if (this.saving || this.disposed) {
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

  /** 提交保存并通知主界面刷新索引范围（防初始化前误点、未授权态误存与双击重入）。 */
  private async onSaveAndClose(): Promise<void> {
    if (!this.canSave() || this.saving || this.closeDialogOpen || this.blockedDialogOpen || this.disposed) {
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
    } finally {
      this.saving = false;
    }
  }

  // —— 左栏：目录树行 ——

  @Builder
  private treeRow(node: TreeNode) {
    if (node.depth === 0) {
      Row({ space: AppSpace.sm }) {
        SymbolGlyph($r('sys.symbol.folder'))
          .fontSize(15)
          .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
          .fontColor([AppColor.folderPrimary, AppColor.folderSecondary])
        Text(node.name)
          .fontSize(AppText.body)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppColor.textSecondary)
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .height(38)
      .padding({ left: AppSpace.md, right: AppSpace.md })
      .alignItems(VerticalAlign.Center)
    } else {
      Row() {
        Row().width((node.depth - 1) * 18)

        Stack() {
          if (!node.loaded || node.children.length > 0) {
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(12)
              .fontColor([AppColor.iconSecondary])
              .rotate({ angle: node.expanded ? 90 : 0 })
              .animation({ duration: 160, curve: Curve.EaseInOut })
          }
        }
        .width(24)
        .height(24)
        .onClick(() => {
          this.vm.onExpand(node);
        })

        this.checkBox(node, this.vm.stateOf(node))

        Text(node.name)
          .fontSize(AppText.body)
          .fontColor(node.blocked ? AppColor.textTertiary : AppColor.textPrimary)
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ left: 6 })

        if (node.blocked) {
          Text('已排除')
            .fontSize(11)
            .fontColor(AppColor.textTertiary)
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(6)
            .backgroundColor(AppColor.surface)
            .border({ width: 0.5, color: AppColor.cardBorder })
            .margin({ left: AppSpace.xs })
        }
      }
      .width('100%')
      .height(38)
      .padding({ left: AppSpace.sm, right: AppSpace.md })
      .margin({ left: AppSpace.xs, right: AppSpace.xs })
      .borderRadius(8)
      .backgroundColor(this.hoveredTreePath === node.path ? AppColor.hover : Color.Transparent)
      .alignItems(VerticalAlign.Center)
      .onHover((isHover: boolean) => {
        this.hoveredTreePath = isHover ? node.path : '';
      })
      .onClick(() => {
        this.vm.onExpand(node);
      })
    }
  }

  private onCheckboxClick(node: TreeNode): void {
    if (node.depth === 0) {
      return;
    }
    if (!node.blocked) {
      this.vm.onToggle(node);
      return;
    }
    if (this.vm.isBlockedBySystem(node.name)) {
      try {
        this.getUIContext().getPromptAction().showToast({
          message: `「${node.name}」为系统托管目录，默认自动排除`,
          duration: 1800,
        });
      } catch (_err) {
        // ignore
      }
      return;
    }
    if (this.blockedDialogOpen || this.closeDialogOpen || this.saving || this.disposed) {
      return;
    }
    this.blockedDialogOpen = true;
    const source: string = this.vm.isBlockedByDefault(node.name) ? '默认排除项' : '自定义排除名单';
    this.getUIContext().getPromptAction().showDialog({
      title: '该目录当前被排除',
      message: `「${node.name}」因${source}被跳过，不会进入索引。关闭该排除后，它会随已选范围一起被索引。`,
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

  @Builder
  private checkBox(node: TreeNode, state: string) {
    Stack() {
      Stack() {
        if (state === STATE_CHECKED) {
          SymbolGlyph($r('sys.symbol.checkmark'))
            .fontSize(11)
            .fontColor([AppColor.textOnBrand])
        } else if (state === STATE_PARTIAL) {
          SymbolGlyph($r('sys.symbol.minus'))
            .fontSize(11)
            .fontColor([AppColor.textOnBrand])
        }
      }
      .width(18)
      .height(18)
      .borderRadius(AppRadius.checkBox)
      .borderWidth(1.4)
      .borderColor(state === STATE_CHECKED || state === STATE_PARTIAL
        ? AppColor.brand
        : AppColor.iconSecondary)
      .backgroundColor(state === STATE_CHECKED || state === STATE_PARTIAL
        ? AppColor.brand
        : Color.Transparent)
    }
    .width(28)
    .height(28)
    .onClick(() => {
      this.onCheckboxClick(node);
    })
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
        this.hoveredGroupId = isHover ? group.id : '';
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
      this.hoveredExcludeName = isHover ? item.name : '';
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
      }

      if (this.vm.customExcludeNames.length > 0) {
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(this.vm.customExcludeNames, (name: string) => {
            Row({ space: 5 }) {
              Text(name)
                .fontSize(11)
                .fontColor(AppColor.textPrimary)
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
