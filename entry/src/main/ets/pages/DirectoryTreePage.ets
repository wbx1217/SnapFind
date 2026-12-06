import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import {
  BlurStrategy, DividerShowType, HdsListItemCard, HdsNavDestination, SuffixCustomBuilder, SuffixSwitch,
  hdsMaterial,
} from '@kit.UIDesignKit';
import { DefaultExclude, EXCLUDE_GROUPS, ExcludeGroup } from '../common/constants/DefaultExcludes';
import { DirectoryNavParam } from '../common/model/NavParams';
import { AppMaterial } from '../common/theme/AppMaterial';
import { AppColor, AppRadius, AppSize, AppSpace, AppText } from '../common/theme/AppTheme';
import { TreeNode } from '../data/model/TreeNode';
import {
  DirectoryTreeViewModel, STATE_CHECKED, STATE_PARTIAL,
} from '../viewmodel/DirectoryTreeViewModel';

/**
 * 目录树：左侧懒加载树 + 右侧已选范围与排除名单（默认项开关 + 自定义项）。
 *
 * 作为 HdsNavigation 的子页面，根节点必须是 HdsNavDestination（起始版本 5.1.0(18)）；
 * 单独用只是普通容器，不具备路由能力。
 *
 * 标题栏同样交给系统：返回图标、标题、副标题（范围 + 未保存标记）由 titleBar 绘制，
 * 页面不再自绘 header——自绘的 header 拿不到系统的返回语义与主题色。
 */
@ComponentV2
export struct DirectoryTreePage {
  @Local vm: DirectoryTreeViewModel = new DirectoryTreeViewModel();
  /** 首次授权后自动进入时为 true，此时「保存并返回」默认亮色方便直接确认；后续编辑时仅在有改动时亮起。 */
  @Local initialSetup: boolean = false;
  /** 与首页共享同一个路由栈，由 Index 的 @Provider('pageInfos') 注入。 */
  @Consumer('pageInfos') pageStack: NavPathStack = new NavPathStack();
  /** 保存成功后通知首页重读扫描配置（由 Index 注入）。 */
  @Consumer('onDirectorySaved') onDirectorySaved: () => void = (): void => {};

  aboutToAppear(): void {
    this.vm.initialize(this.getUIContext().getHostContext() as common.UIAbilityContext);
  }

  build() {
    HdsNavDestination() {
      Column() {
        Row() {
          Column() {
            if (!this.vm.ready) {
              Text('加载中…')
                .fontSize(AppText.caption)
                .fontColor(AppColor.textTertiary)
                .padding(AppSpace.xl)
            } else {
              List() {
                ForEach(this.vm.visible, (node: TreeNode) => {
                  ListItem() {
                    this.treeRow(node)
                  }
                }, (node: TreeNode) =>
                  `${node.path}|${node.expanded}|${this.vm.stateOf(node)}|${node.blocked}`)
              }
              .width('100%')
              .layoutWeight(1)
            }
          }
          .layoutWeight(3)
          .height('100%')

          // 右侧用 List 而不是 Scroll + Column：
          // 每张卡片就是一个 ListItem，滚动、惯性、滚动条、屏外回收都交给 List；
          // 只有当可交互行需要 HdsListItem（行级悬停/按压/横滑/选中语义）时，
          // List 才能直接承载它——这也是后续继续迁 HDS 行的前提。
          List() {
            ListItem() {
              this.selectionSection()
            }

            ListItem() {
              // ListItem 只收一个子组件；@Builder 在这里是「内容片段」，
              // 由这层 Column 收拢成一棵子树。
              Column() {
                this.excludeSection()
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
            }
          }
          .layoutWeight(2)
          .height('100%')
          .padding({ left: AppSpace.lg, right: AppSpace.xl, top: AppSpace.sm, bottom: AppSpace.sm })
          .border({ width: { left: 0.5 }, color: AppColor.divider })
          .scrollBar(BarState.Auto)
        }
        .layoutWeight(1)
        .width('100%')
        .padding({ top: AppSpace.xs })

        Divider()
          .width('100%')
          .color(AppColor.divider)

        // 桌面端动作区右对齐；「返回」与「保存并返回」语义不同，必须都留着。
        Row({ space: AppSpace.sm }) {
          Blank()
          // 次要动作是文字按钮，不铺一块灰底：底色块会让两个按钮抢同一层注意力。
          Button('返回')
            .type(ButtonType.Normal)
            .height(36)
            .borderRadius(AppRadius.button)
            .padding({ left: AppSpace.lg, right: AppSpace.lg })
            .fontSize(AppText.body)
            .backgroundColor(Color.Transparent)
            .fontColor(AppColor.textSecondary)
            .onClick(() => {
              this.onBack();
            })
          Button('保存并返回')
            .type(ButtonType.Normal)
            .height(36)
            .borderRadius(AppRadius.button)
            .padding({ left: AppSpace.xl, right: AppSpace.xl })
            .fontSize(AppText.body)
            .backgroundColor((this.initialSetup || this.vm.dirty) ? AppColor.brand : AppColor.fill)
            .fontColor((this.initialSetup || this.vm.dirty) ? AppColor.textOnBrand : AppColor.textTertiary)
            .onClick(() => {
              this.onSaveAndBack();
            })
        }
        .width('100%')
        .padding({ left: AppSpace.xl, right: AppSpace.xl, top: AppSpace.md, bottom: AppSpace.md })
      }
      .width('100%')
      .height('100%')
      .backgroundColor(AppColor.pageAlt)
    }
    .titleBar({
      content: {
        // 未保存标记进副标题，颜色交给系统，不再自绘一个橙色小字。
        title: { mainTitle: '选择索引目录', subTitle: this.subtitle() },
        backIcon: {
          icon: $r('sys.symbol.chevron_left'),
          label: '返回',
          action: (): void => {
            this.onBack();
          },
        },
        divider: { showType: DividerShowType.ON },
      },
      // 同首页：标题栏占位声明为组件级安全区，否则左树/右栏会被标题栏盖住顶部。
      enableComponentSafeArea: true,
      style: {
        originalStyle: {
          backgroundStyle: { backgroundColor: AppColor.pageAlt },
          contentStyle: {
            backIconStyle: { backgroundColor: Color.Transparent, iconColor: AppColor.iconPrimary },
          },
        },
        // 材质与模糊都交给 HDS 策略：ADAPTIVE 表示跟随设备能力，能力不足自动退回纯色。
        blurStrategy: BlurStrategy.ADAPTIVE,
        systemMaterialEffect: {
          materialType: hdsMaterial.MaterialType.ADAPTIVE,
          materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE,
        },
        scrollEffectOpts: { enableScrollEffect: false },
      },
    })
    .onReady((ctx: NavDestinationContext) => {
      const param: Object | undefined = ctx.pathInfo.param as Object | undefined;
      if (param instanceof DirectoryNavParam) {
        this.initialSetup = param.initialSetup;
      }
    })
    // 返回手势/返回键：有未保存改动时先确认，否则交回系统出栈。
    .onBackPressed((): boolean => this.handleBack())
  }

  /** 副标题：范围摘要 + 是否未保存。 */
  private subtitle(): string {
    const base: string = this.vm.countLabel();
    return this.vm.dirty ? `${base} · 未保存` : base;
  }

  private handleBack(): boolean {
    if (!this.vm.dirty || !this.vm.ready) {
      return false;
    }
    this.onBack();
    return true;
  }

  /** 「返回」= 放弃本次编辑：不写盘，内存改动随页面销毁一起丢掉。 */
  private onBack(): void {
    if (!this.vm.dirty) {
      this.pageStack.pop();
      return;
    }
    // 有改动时必问一句：静默丢弃会让用户以为已经保存，回去却发现索引范围没变。
    this.getUIContext().getPromptAction().showDialog({
      title: '放弃未保存的修改？',
      message: '本次在目录范围和排除名单上的改动不会生效，原有索引保持不变。',
      buttons: [
        { text: '继续编辑', color: AppColor.textSecondary },
        { text: '放弃修改', color: AppColor.alert },
      ],
    }).then((result: promptAction.ShowDialogSuccessResponse) => {
      if (result.index === 1) {
        this.pageStack.pop();
      }
    }).catch(() => {
      // 弹窗不可用：留在页面，避免误丢改动。
    });
  }

  /** 「保存并返回」= 提交配置；首次进入或有修改时均落盘保存，保证界面与持久化严格一致。 */
  private async onSaveAndBack(): Promise<void> {
    if (!this.vm.dirty && !this.initialSetup) {
      this.pageStack.pop();
      return;
    }
    const ok: boolean = await this.vm.save();
    if (ok) {
      // 先通知再出栈：首页据此重读配置，配置没变则不会重扫。
      this.onDirectorySaved();
      this.pageStack.pop();
    }
  }

  // —— 左树 ——

  @Builder
  treeRow(node: TreeNode) {
    if (node.depth === 0) {
      // 根目录就是「范围」本身：不是可选项，也不是可折叠容器。
      // 之前给它画展开箭头 + 复选框，等于把容器当成一个可操作项：
      // 用户会数成「已选 1 个目录」，也会去点它把整棵树折起来。
      Row({ space: AppSpace.sm }) {
        SymbolGlyph($r('sys.symbol.folder'))
          .fontSize(16)
          .fontColor([AppColor.iconSecondary])
        Text(node.name)
          .fontSize(AppText.body)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppColor.textSecondary)
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .height(AppSize.treeRow)
      .padding({ left: AppSize.gutter, right: AppSpace.md })
      .alignItems(VerticalAlign.Center)
    } else {
      Row() {
        // 缩进从一级目录开始算：根行是标题，子行才需要体现层级。
        Row().width((node.depth - 1) * AppSize.indent)

        Stack() {
          // 空目录不画箭头：画了却点不开，用户会以为点击失灵。
          if (!node.loaded || node.children.length > 0) {
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(14)
              .fontColor([AppColor.iconSecondary])
              .rotate({ angle: node.expanded ? 90 : 0 })
              .animation({ duration: 160, curve: Curve.EaseInOut })
          }
        }
        .width(28)
        .height(28)
        .onClick(() => {
          // ArkUI 的点击不会向父组件冒泡，点箭头只展开，不会顺带切换勾选。
          this.vm.onExpand(node);
        })

        this.checkBox(node)

        Text(node.name)
          .fontSize(AppText.body)
          .fontColor(node.blocked ? AppColor.textTertiary : AppColor.textPrimary)
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ left: AppSpace.sm })

        if (node.blocked) {
          Text('已排除')
            .fontSize(AppText.caption)
            .fontColor(AppColor.textTertiary)
            .margin({ left: AppSpace.sm })
        }
      }
      .width('100%')
      .height(AppSize.treeRow)
      .padding({ left: AppSize.gutter, right: AppSpace.md })
      .alignItems(VerticalAlign.Center)
      .hoverEffect(HoverEffect.Highlight)
      .onClick(() => {
        // 点击目录行本身用于展开/收起子目录；只有精准点击复选框才会切换勾选。
        this.vm.onExpand(node);
      })
    }
  }

  /**
   * 精准点击复选框才触发勾选/取消：
   * - 系统托管目录（Trash/Recent/appdata）默认排除，给出提示；
   * - 被可配置排除项挡住的目录弹确认让用户决定"保持排除"还是"关闭排除并纳入"。
   */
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
    const source: string = this.vm.isBlockedByDefault(node.name) ? '默认排除项' : '自定义排除名单';
    this.getUIContext().getPromptAction().showDialog({
      title: '该目录当前被排除',
      message: `「${node.name}」因${source}被跳过，不会进入索引。关闭该排除后，它会随已选范围一起被索引。`,
      buttons: [
        { text: '保持排除', color: AppColor.textSecondary },
        { text: '关闭排除并纳入', color: AppColor.textEmphasize },
      ],
    }).then((result: promptAction.ShowDialogSuccessResponse) => {
      if (result.index === 1) {
        this.vm.includeBlockedDirectory(node);
      }
    }).catch(() => {
      // 取消或弹窗不可用：保持现有排除状态。
    });
  }

  /**
   * 三态勾选框：独立承接点击（ArkUI 子组件点击不向上冒泡，不会触发整行的展开/收起）。
   * 外层给 28x28 居中热区，既保证精准点击到复选框才打勾，又避免鼠标点偏。
   */
  @Builder
  checkBox(node: TreeNode) {
    Stack() {
      Stack() {
        if (this.vm.stateOf(node) === STATE_CHECKED) {
          SymbolGlyph($r('sys.symbol.checkmark'))
            .fontSize(13)
            .fontColor([AppColor.textOnBrand])
        } else if (this.vm.stateOf(node) === STATE_PARTIAL) {
          SymbolGlyph($r('sys.symbol.minus'))
            .fontSize(13)
            .fontColor([AppColor.textOnBrand])
        }
      }
      .width(AppSize.checkBox)
      .height(AppSize.checkBox)
      .borderRadius(AppRadius.checkBox)
      .borderWidth(1.5)
      .borderColor(this.vm.stateOf(node) === STATE_CHECKED || this.vm.stateOf(node) === STATE_PARTIAL
        ? AppColor.brand
        : AppColor.iconSecondary)
      .backgroundColor(this.vm.stateOf(node) === STATE_CHECKED || this.vm.stateOf(node) === STATE_PARTIAL
        ? AppColor.brand
        : Color.Transparent)
    }
    .width(28)
    .height(28)
    .onClick(() => {
      this.onCheckboxClick(node);
    })
  }

  // —— 右侧：已选范围 ——

  @Builder
  selectionSection() {
    // ListItem 只收一个子组件：分组标题与卡片必须在同一个根里。
    Column() {
      // 计数直接写在 Text 里，不走 @Builder 参数：参数是值传递，
      // V2 下不会随 @Trace 变化重新求值，计数会一直停在初始的 0。
      Row() {
        Text('已选范围')
          .fontSize(AppText.caption)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppColor.textSecondary)
        Blank()
        Text(`${this.vm.includes.length} 个目录`)
          .fontSize(AppText.caption)
          .fontColor(AppColor.textTertiary)
      }
      .width('100%')
      .height(32)
      .padding({ left: AppSpace.xs, right: AppSpace.xs })

      Column() {
        ForEach(this.vm.includes, (path: string) => {
          Row({ space: AppSpace.sm }) {
            SymbolGlyph($r('sys.symbol.folder'))
              .fontSize(14)
              .fontColor([AppColor.iconSecondary])
            Text(this.shortPath(path))
              .fontSize(AppText.body)
              .fontColor(AppColor.textPrimary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
          .width('100%')
          .height(36)
        }, (path: string) => path)

        if (this.vm.excludes.length > 0) {
          Divider()
            .color(AppColor.divider)
            .margin({ top: AppSpace.xs, bottom: AppSpace.xs })

          Row({ space: AppSpace.sm }) {
            SymbolGlyph($r('sys.symbol.minus'))
              .fontSize(12)
              .fontColor([AppColor.alert])
            Text(`其中 ${this.vm.excludes.length} 个子目录被排除`)
              .fontSize(AppText.caption)
              .fontColor(AppColor.textSecondary)
          }
          .width('100%')
          .height(28)

          ForEach(this.vm.excludes, (path: string) => {
            Row({ space: AppSpace.sm }) {
              Row().width(12)
              Text(this.shortPath(path))
                .fontSize(AppText.caption)
                .fontColor(AppColor.textSecondary)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            }
            .width('100%')
            .height(28)
          }, (path: string) => `excluded|${path}`)
        }
      }
      .width('100%')
      .padding({ left: AppSpace.md, right: AppSpace.md, top: AppSpace.xs, bottom: AppSpace.xs })
      .backgroundColor(AppColor.surface)
      .borderRadius(AppRadius.card)
      .border({ width: 0.5, color: AppColor.cardBorder })
      .visualEffect(AppMaterial.lightCard())
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  // —— 右侧：排除名单 ——

  @Builder
  excludeSection() {
    Row().width('100%').height(AppSpace.xl)

    Row() {
      Text('默认排除项')
        .fontSize(AppText.caption)
        .fontWeight(FontWeight.Medium)
        .fontColor(AppColor.textSecondary)
      Blank()
      Text(`生效 ${this.vm.effectiveCount} 项`)
        .fontSize(AppText.caption)
        .fontColor(AppColor.textTertiary)
    }
    .width('100%')
    .height(32)
    .padding({ left: AppSpace.xs, right: AppSpace.xs })

    Text('关闭某项后，同名目录会重新参与索引与勾选。')
      .fontSize(AppText.caption)
      .fontColor(AppColor.textTertiary)
      .width('100%')
      .padding({ left: AppSpace.xs })
      .margin({ bottom: AppSpace.sm })

    ForEach(EXCLUDE_GROUPS, (group: ExcludeGroup) => {
      this.excludeGroup(group)
    }, (group: ExcludeGroup) => group.id)

    Text('自定义排除')
      .fontSize(AppText.caption)
      .fontWeight(FontWeight.Medium)
      .fontColor(AppColor.textSecondary)
      .width('100%')
      .padding({ left: AppSpace.xs })
      .margin({ top: AppSpace.lg, bottom: AppSpace.sm })

    Row({ space: AppSpace.sm }) {
      TextInput({ text: this.vm.newExcludeName, placeholder: '目录名，精确匹配、忽略大小写' })
        .layoutWeight(1)
        .height(36)
        .fontSize(AppText.body)
        .backgroundColor(AppColor.fill)
        .borderRadius(AppRadius.field)
        .padding({ left: AppSpace.md, right: AppSpace.md })
        .placeholderColor(AppColor.textTertiary)
        .placeholderFont({ size: AppText.body })
        .onChange((value: string) => {
          this.vm.newExcludeName = value;
        })
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.plus'))
          .fontSize(18)
          .fontColor([AppColor.textEmphasize])
      }
      .width(36)
      .height(36)
      .backgroundColor(AppColor.fill)
      .onClick(() => {
        this.vm.addCustomName();
      })
    }
    .width('100%')

    if (this.vm.customExcludeNames.length > 0) {
      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(this.vm.customExcludeNames, (name: string) => {
          Row({ space: AppSpace.xs }) {
            Text(name)
              .fontSize(AppText.caption)
              .fontColor(AppColor.textPrimary)
            SymbolGlyph($r('sys.symbol.xmark'))
              .fontSize(10)
              .fontColor([AppColor.textTertiary])
          }
          .height(28)
          .padding({ left: AppSpace.md, right: AppSpace.sm })
          .margin({ top: AppSpace.sm, right: AppSpace.sm })
          .backgroundColor(AppColor.fill)
          .borderRadius(AppRadius.pill)
          .onClick(() => {
            this.vm.removeCustomName(name);
          })
        }, (name: string) => `custom|${name}`)
      }
      .width('100%')
    }
  }

  @Builder
  excludeGroup(group: ExcludeGroup) {
    Column() {
      // 分组标题行也不再是裸 Row：交给 HdsListItemCard，
      // 行高、悬停/按压态、无障碍播报与下面的开关行同一套规格。
      //
      // C 区用自定义构建器，是为了保住「生效计数 + 会转的箭头」：
      // 现成的 SuffixTextAndArrow 箭头是静态的，展开后不会转，等于丢了状态反馈。
      HdsListItemCard({
        textItem: {
          primaryText: { text: group.label },
        },
        suffixItem: new SuffixCustomBuilder((): void => {
          this.groupSuffix(group)
        }),
        cardBackgroundColor: Color.Transparent,
        cardBorderRadius: 0,
        cardHeight: 44,
        cardId: `exclude_group_${group.id}`,
        onClick: (): void => {
          this.vm.toggleGroup(group.id);
        },
      })
        .width('100%')

      if (this.vm.isGroupExpanded(group.id)) {
        Text(group.hint)
          .fontSize(AppText.caption)
          .fontColor(AppColor.textTertiary)
          .width('100%')
          .margin({ bottom: AppSpace.xs })

        ForEach(this.vm.itemsInGroup(group.id), (item: DefaultExclude) => {
          // 行用 HdsListItemCard + SuffixSwitch：行高、文案层级、开关规格、
          // 悬停与无障碍语义都由 HDS 给，不再自己拼 Row + Toggle。
          // 背景与圆角清零，让它融进上面那张分组卡片，而不是每行各长一张卡。
          HdsListItemCard({
            textItem: {
              primaryText: { text: item.name },
              secondaryText: { text: item.note },
            },
            suffixItem: new SuffixSwitch({
              isCheck: this.vm.isDefaultEnabled(item.name),
              onChange: (isOn: boolean): void => {
                this.vm.toggleDefault(item.name, isOn);
              },
            }),
            cardBackgroundColor: Color.Transparent,
            cardBorderRadius: 0,
            cardHeight: 56,
            cardId: `exclude_item_${item.name}`,
          })
            .width('100%')
        }, (item: DefaultExclude) => `${group.id}|${item.name}|${this.vm.isDefaultEnabled(item.name)}`)
      }
    }
    .width('100%')
    .padding({ left: AppSpace.md, right: AppSpace.md })
    .backgroundColor(AppColor.surface)
    .borderRadius(AppRadius.card)
    .border({ width: 0.5, color: AppColor.cardBorder })
    .visualEffect(AppMaterial.lightCard())
    .margin({ bottom: AppSpace.sm })
  }

  /** 分组标题行 C 区：生效计数 + 展开箭头（展开时朝下）。 */
  @Builder
  groupSuffix(group: ExcludeGroup) {
    Row({ space: AppSpace.sm }) {
      Text(`${this.vm.groupEnabledCount(group.id)}/${this.vm.itemsInGroup(group.id).length}`)
        .fontSize(AppText.caption)
        .fontColor(AppColor.textTertiary)
      SymbolGlyph(this.vm.isGroupExpanded(group.id)
        ? $r('sys.symbol.chevron_down')
        : $r('sys.symbol.chevron_right'))
        .fontSize(14)
        .fontColor([AppColor.iconSecondary])
    }
  }

  private shortPath(path: string): string {
    const root: string = this.vm.authorizedPath;
    if (root.length > 0 && path.startsWith(root)) {
      const rest: string = path.substring(root.length);
      return rest.length > 0 ? `个人${rest}` : '个人';
    }
    return path;
  }
}

/**
 * 系统路由表入口。
 *
 * 函数名必须与 router_map.json 的 buildFunction 完全一致，否则编译时报错；
 * 页面组件本身也要 export，否则路由表加载不到。
 */
@Builder
export function DirectoryTreePageBuilder() {
  DirectoryTreePage()
}
