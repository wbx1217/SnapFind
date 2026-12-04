import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { HdsNavDestination } from '@kit.UIDesignKit';
import { DefaultExclude, EXCLUDE_GROUPS, ExcludeGroup } from '../common/constants/DefaultExcludes';
import { TreeNode } from '../data/model/TreeNode';
import {
  DirectoryTreeViewModel, STATE_CHECKED, STATE_PARTIAL,
} from '../viewmodel/DirectoryTreeViewModel';

/**
 * 目录树：左侧懒加载树 + 右侧已选范围与排除名单（默认项开关 + 自定义项）。
 *
 * 作为 HdsNavigation 的子页面，根节点必须是 HdsNavDestination（起始版本 5.1.0(18)）；
 * 单独用只是普通容器，不具备路由能力。
 */
@ComponentV2
export struct DirectoryTreePage {
  @Local vm: DirectoryTreeViewModel = new DirectoryTreeViewModel();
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
        this.header()

        Row() {
          Column() {
            if (!this.vm.ready) {
              Text('加载中…').fontSize(13).fontColor('#8A9099').padding(20)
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
              .divider({ strokeWidth: 1, color: '#F1F3F5' })
            }
          }
          .layoutWeight(3)
          .height('100%')

          Scroll() {
            Column() {
              this.selectionSection()
              this.excludeSection()
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }
          .layoutWeight(2)
          .height('100%')
          .padding({ left: 16, right: 20, top: 4, bottom: 8 })
          .border({ width: { left: 1 }, color: '#F1F3F5' })
          .align(Alignment.TopStart)
          .scrollBar(BarState.Auto)
        }
        .layoutWeight(1)
        .width('100%')

        if (this.vm.message.length > 0) {
          Text(this.vm.message)
            .fontSize(12)
            .fontColor('#8A9099')
            .width('100%')
            .padding({ left: 20, right: 20, top: 6, bottom: 6 })
        }

        Button('保存并返回')
          .width('calc(100% - 40vp)')
          .margin({ top: 8, bottom: 14 })
          .backgroundColor(this.vm.dirty ? '#0A59F7' : '#F1F3F5')
          .fontColor(this.vm.dirty ? '#FFFFFF' : '#6B7785')
          .onClick(() => {
            this.onSaveAndBack();
          })
      }
      .width('100%')
      .height('100%')
      .backgroundColor('#FFFFFF')
    }
    // 标题栏自绘，故隐藏 HdsNavDestination 自带标题栏。
    .hideTitleBar(true)
    // 返回手势/返回键：有未保存改动时先确认，否则交回系统出栈。
    .onBackPressed((): boolean => this.handleBack())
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
        { text: '继续编辑', color: '#6B7785' },
        { text: '放弃修改', color: '#D00000' },
      ],
    }).then((result: promptAction.ShowDialogSuccessResponse) => {
      if (result.index === 1) {
        this.pageStack.pop();
      }
    }).catch(() => {
      // 弹窗不可用：留在页面，避免误丢改动。
    });
  }

  /** 「保存并返回」= 提交配置；回到主页后由配置比对决定是否重扫。 */
  private async onSaveAndBack(): Promise<void> {
    if (!this.vm.dirty) {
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

  @Builder
  header() {
    Row() {
      Button('返回')
        .fontSize(13)
        .backgroundColor('#F1F3F5')
        .fontColor('#1F2933')
        .onClick(() => {
          this.onBack();
        })
      Text('选择索引目录')
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .margin({ left: 12 })
      Blank()
      if (this.vm.dirty) {
        Text('未保存')
          .fontSize(11)
          .fontColor('#D97706')
          .margin({ right: 10 })
      }
      Text(this.vm.countLabel())
        .fontSize(13)
        .fontColor('#6B7785')
    }
    .width('100%')
    .padding({ left: 20, right: 20, top: 14, bottom: 10 })
  }

  // —— 左树 ——

  @Builder
  treeRow(node: TreeNode) {
    Row() {
      Row().width(node.depth * 16)

      Text(node.loaded && node.children.length === 0 ? ' ' : (node.expanded ? '▾' : '▸'))
        .fontSize(12)
        .fontColor('#6B7785')
        .width(18)
        .textAlign(TextAlign.Center)
        .onClick(() => {
          this.vm.onExpand(node);
        })

      // 根目录是容器，不参与勾选：它天然是扫描起点，给出复选框只会让人
      // 以为「已选 1 个目录」，把容器算成了一个选择项。
      if (node.depth > 0) {
        this.checkBox(node)
      }

      Text(node.name)
        .fontSize(14)
        .fontWeight(node.depth === 0 ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(node.blocked ? '#B8BEC7' : '#1F2933')
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ left: 8 })

      if (node.blocked) {
        Text('已排除')
          .fontSize(11)
          .fontColor('#B8BEC7')
      }
    }
    .width('100%')
    .height(36)
    .padding({ right: 12 })
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.onRowClick(node);
    })
  }

  /**
   * 被名单挡住的目录不静默忽略：弹确认让用户决定"保持排除"还是"关闭该排除并纳入"。
   * 直接跳过会让用户以为点击失灵；悄悄纳入又会绕过他设的全局规则。
   */
  private onRowClick(node: TreeNode): void {
    // 根目录不可勾选，点一下只做展开/收起，和左侧箭头同义。
    if (node.depth === 0) {
      this.vm.onExpand(node);
      return;
    }
    if (!node.blocked) {
      this.vm.onToggle(node);
      return;
    }
    const source: string = this.vm.isBlockedByDefault(node.name) ? '默认排除项' : '自定义排除名单';
    this.getUIContext().getPromptAction().showDialog({
      title: '该目录当前被排除',
      message: `「${node.name}」因${source}被跳过，不会进入索引。关闭该排除后，它会随已选范围一起被索引。`,
      buttons: [
        { text: '保持排除', color: '#6B7785' },
        { text: '关闭排除并纳入', color: '#0A59F7' },
      ],
    }).then((result: promptAction.ShowDialogSuccessResponse) => {
      if (result.index === 1) {
        this.vm.includeBlockedDirectory(node);
      }
    }).catch(() => {
      // 取消或弹窗不可用：保持现有排除状态。
    });
  }

  @Builder
  checkBox(node: TreeNode) {
    Stack() {
      if (this.vm.stateOf(node) === STATE_CHECKED) {
        Text('✓')
          .fontSize(12)
          .fontColor('#FFFFFF')
      } else if (this.vm.stateOf(node) === STATE_PARTIAL) {
        Text('−')
          .fontSize(12)
          .fontColor('#0A59F7')
      }
    }
    .width(18)
    .height(18)
    .borderRadius(4)
    .borderWidth(1)
    .borderColor(node.blocked ? '#DCE0E5' : '#0A59F7')
    .backgroundColor(this.vm.stateOf(node) === STATE_CHECKED ? (node.blocked ? '#DCE0E5' : '#0A59F7') : '#FFFFFF')
  }

  // —— 右侧：已选范围 ——

  @Builder
  selectionSection() {
    Text('已选范围')
      .fontSize(14)
      .fontWeight(FontWeight.Medium)
      .width('100%')
      .margin({ top: 4, bottom: 4 })

    Text(this.vm.summary())
      .fontSize(12)
      .fontColor('#8A9099')
      .width('100%')
      .margin({ bottom: 6 })

    ForEach(this.vm.includes, (path: string) => {
      Text(this.shortPath(path))
        .fontSize(12)
        .fontColor('#1F2933')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
        .padding({ top: 3, bottom: 3 })
    }, (path: string) => path)

    if (this.vm.excludes.length > 0) {
      Text('以下子目录已从范围中排除')
        .fontSize(11)
        .fontColor('#8A9099')
        .width('100%')
        .margin({ top: 8, bottom: 2 })

      ForEach(this.vm.excludes, (path: string) => {
        Row() {
          Text('−')
            .fontSize(12)
            .fontColor('#D00000')
            .width(12)
          Text(this.shortPath(path))
            .fontSize(12)
            .fontColor('#6B7785')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
        .width('100%')
        .padding({ top: 3, bottom: 3 })
      }, (path: string) => `excluded|${path}`)
    }
  }

  // —— 右侧：排除名单 ——

  @Builder
  excludeSection() {
    Divider()
      .width('100%')
      .margin({ top: 10, bottom: 10 })

    Row() {
      Text('排除名单')
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
      Blank()
      Text(`生效 ${this.vm.effectiveCount} 项`)
        .fontSize(12)
        .fontColor('#8A9099')
    }
    .width('100%')

    Text('关闭某项后，同名目录会重新参与索引与勾选。')
      .fontSize(11)
      .fontColor('#8A9099')
      .width('100%')
      .margin({ top: 2, bottom: 6 })

    ForEach(EXCLUDE_GROUPS, (group: ExcludeGroup) => {
      this.excludeGroup(group)
    }, (group: ExcludeGroup) => group.id)

    Text('自定义排除')
      .fontSize(13)
      .fontWeight(FontWeight.Medium)
      .width('100%')
      .margin({ top: 12, bottom: 6 })

    Row() {
      TextInput({ text: this.vm.newExcludeName, placeholder: '目录名，精确匹配、忽略大小写' })
        .layoutWeight(1)
        .height(32)
        .fontSize(12)
        .onChange((value: string) => {
          this.vm.newExcludeName = value;
        })
      Button('添加')
        .fontSize(12)
        .height(32)
        .margin({ left: 8 })
        .onClick(() => {
          this.vm.addCustomName();
        })
    }
    .width('100%')

    ForEach(this.vm.customExcludeNames, (name: string) => {
      Row() {
        Text(name)
          .fontSize(12)
          .fontColor('#1F2933')
          .layoutWeight(1)
        Text('移除')
          .fontSize(12)
          .fontColor('#D00000')
          .onClick(() => {
            this.vm.removeCustomName(name);
          })
      }
      .width('100%')
      .padding({ top: 6, bottom: 6 })
    }, (name: string) => `custom|${name}`)
  }

  @Builder
  excludeGroup(group: ExcludeGroup) {
    Row() {
      Text(group.label)
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
      Text(`生效 ${this.vm.groupEnabledCount(group.id)}/${this.vm.itemsInGroup(group.id).length}`)
        .fontSize(11)
        .fontColor('#8A9099')
        .margin({ left: 8 })
      Blank()
      Text(this.vm.isGroupExpanded(group.id) ? '▾' : '▸')
        .fontSize(11)
        .fontColor('#6B7785')
        .width(16)
        .textAlign(TextAlign.Center)
    }
    .width('100%')
    .height(34)
    .margin({ top: 6 })
    .onClick(() => {
      this.vm.toggleGroup(group.id);
    })

    if (this.vm.isGroupExpanded(group.id)) {
      Text(group.hint)
        .fontSize(11)
        .fontColor('#8A9099')
        .width('100%')
        .margin({ top: 2, bottom: 2 })

      ForEach(this.vm.itemsInGroup(group.id), (item: DefaultExclude) => {
        Row() {
          Column() {
            Text(item.name)
              .fontSize(12)
              .fontColor(this.vm.isDefaultEnabled(item.name) ? '#1F2933' : '#8A9099')
            Text(item.note)
              .fontSize(10)
              .fontColor('#B8BEC7')
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          Toggle({ type: ToggleType.Switch, isOn: this.vm.isDefaultEnabled(item.name) })
            .onChange((isOn: boolean) => {
              this.vm.toggleDefault(item.name, isOn);
            })
        }
        .width('100%')
        .padding({ top: 4, bottom: 4 })
        .alignItems(VerticalAlign.Center)
      }, (item: DefaultExclude) => `${group.id}|${item.name}|${this.vm.isDefaultEnabled(item.name)}`)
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
