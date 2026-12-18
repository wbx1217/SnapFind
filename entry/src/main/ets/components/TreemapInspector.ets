import { common } from '@kit.AbilityKit';
import { TreemapKindStat, TreemapTile, TreemapTopItem } from 'libfilesearch.so';
import { TREEMAP_ANIM_ZOOM_IN } from '../common/constants/AppConfig';
import { AppColor, AppRadius, AppSpace, AppText } from '../common/theme/AppTheme';
import { TreemapPalette } from '../common/theme/TreemapPalette';
import { formatSize } from '../common/util/FormatUtils';
import { FileActionService } from '../data/service/FileActionService';
import { TreemapViewModel } from '../viewmodel/TreemapViewModel';

const PANEL_WIDTH: number = 272;

interface MixSegment {
  key: string;
  color: string;
  width: number;
}

/**
 * 空间分布右侧可折叠详情栏（M3 静态版）。
 *
 * 只读取 TreemapViewModel 的状态；所有文件动作都经 FileActionService，
 * 与列表右键菜单共用同一套语义，不在 UI 层另造文件模型。
 */
@ComponentV2
export struct TreemapInspector {
  @Require @Param vm: TreemapViewModel;
  @Event onInteract: () => void = (): void => {};
  @Event onSearchInDir: (dirPath: string) => void = (_dirPath: string): void => {};
  @Event onRequestDeleteTile: (tile: TreemapTile) => void = (_tile: TreemapTile): void => {};

  private lastTopClickAt: number = 0;
  private lastTopClickPath: string = '';

  private isTopSelected(path: string): boolean {
    return this.vm.selectedTile !== null && this.vm.selectedTile.path === path;
  }

  private totalKindBytes(): number {
    let sum: number = 0;
    for (const stat of this.vm.kindStats) {
      const bytes: number = Number(stat.bytes);
      if (Number.isFinite(bytes) && bytes > 0) {
        sum += bytes;
      }
    }
    return sum;
  }

  private share(bytes: string): number {
    const total: number = this.totalKindBytes();
    if (total <= 0) {
      return 0;
    }
    const value: number = Number(bytes);
    if (!Number.isFinite(value) || value <= 0) {
      return 0;
    }
    return Math.min(100, Math.max(0, (value / total) * 100));
  }

  private showToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 1500 });
    } catch (_err) {
      // ignore
    }
  }

  private async openTile(tile: TreemapTile): Promise<void> {
    if (tile.isOthers) {
      return;
    }
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.openFile(context, tile.path, tile.isDir);
    if (!ok) {
      this.showToast(tile.isDir ? '打开文件夹失败' : '未找到可打开此文件的应用');
    }
  }

  private async copyTilePath(tile: TreemapTile): Promise<void> {
    if (tile.isOthers) {
      return;
    }
    const ok: boolean = await FileActionService.copyPath(tile.path);
    this.showToast(ok ? '已复制文件路径' : '复制路径失败');
  }

  private async openTopItem(item: TreemapTopItem): Promise<void> {
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.openFile(context, item.path, item.isDir);
    if (!ok) {
      this.showToast(item.isDir ? '打开文件夹失败' : '未找到可打开此文件的应用');
    }
  }

  /** 构成条分段：先归一化再画，避免浮点误差让百分比总和越过 100% 而被容器裁出空白。 */
  private mixSegments(): MixSegment[] {
    const out: MixSegment[] = [];
    const total: number = this.totalKindBytes();
    if (total <= 0) {
      return out;
    }
    let acc: number = 0;
    for (const stat of this.vm.kindStats) {
      const bytes: number = Number(stat.bytes);
      if (!Number.isFinite(bytes) || bytes <= 0) {
        continue;
      }
      const raw: number = (bytes / total) * 100;
      if (raw <= 0) {
        continue;
      }
      const width: number = Math.max(1.5, Math.min(100 - acc, raw));
      acc += width;
      out.push({ key: `${stat.kind}`, color: TreemapPalette.base(stat.kind), width: width });
    }
    if (out.length > 0 && acc < 100) {
      out[out.length - 1].width += 100 - acc;
    }
    return out;
  }

  @Builder
  private mixBar() {
    Row() {
      ForEach(this.mixSegments(), (seg: MixSegment) => {
        Row()
          .width(`${seg.width.toFixed(3)}%`)
          .height(10)
          .backgroundColor(seg.color)
      }, (seg: MixSegment): string => seg.key)
    }
    .width('100%')
    .height(10)
    .borderRadius(5)
    .clip(true)
    .constraintSize({ maxWidth: '100%' })
    .backgroundColor(AppColor.subtleSurface)
    .border({ width: 0.5, color: AppColor.cardBorder })
  }

  @Builder
  private topItemRow(item: TreemapTopItem) {
    Row({ space: AppSpace.sm }) {
      Row()
        .width(7)
        .height(7)
        .borderRadius(4)
        .backgroundColor(TreemapPalette.base(item.kind))
      Text(item.name)
        .fontSize(AppText.caption)
        .fontColor(AppColor.textPrimary)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      Text(formatSize(item.bytes))
        .fontSize(AppText.micro)
        .fontColor(AppColor.textSecondary)
    }
    .width('100%')
    .height(30)
    .padding({ left: AppSpace.sm, right: AppSpace.sm })
    .borderRadius(8)
    .backgroundColor(
      this.isTopSelected(item.path)
        ? AppColor.rowSelected
        : (this.vm.hoveredId === item.path ? AppColor.rowHover : Color.Transparent)
    )
    .onHover((isHover: boolean) => {
      if (isHover) {
        this.vm.onHover(item.path);
      } else if (this.vm.hoveredId === item.path) {
        // 只有当前悬停项仍是自己时才清空：相邻行快速切换时，迟到的 leave 不能把新行的悬停清掉（P2-23）。
        this.vm.onHover('');
      }
    })
    .onClick(() => {
      this.onInteract();
      this.vm.selectByPath(item.path);
      const now: number = Date.now();
      if (now - this.lastTopClickAt <= 320 && this.lastTopClickPath === item.path) {
        this.lastTopClickAt = 0;
        this.lastTopClickPath = '';
        if (item.isDir) {
          this.vm.setRootPath(item.path, TREEMAP_ANIM_ZOOM_IN);
        } else {
          this.openTopItem(item);
        }
      } else {
        this.lastTopClickAt = now;
        this.lastTopClickPath = item.path;
      }
    })
  }

  private selectedName(): string {
    return this.vm.selectedTile !== null ? this.vm.selectedTile.name : '';
  }

  private selectedPath(): string {
    return this.vm.selectedTile !== null ? this.vm.selectedTile.path : '';
  }

  private selectedBytes(): string {
    return this.vm.selectedTile !== null ? this.vm.selectedTile.bytes : '0';
  }

  private selectedFiles(): number {
    return this.vm.selectedTile !== null ? this.vm.selectedTile.files : 0;
  }

  private selectedKind(): number {
    return this.vm.selectedTile !== null ? this.vm.selectedTile.kind : 0;
  }

  private selectedIsDir(): boolean {
    return this.vm.selectedTile !== null && this.vm.selectedTile.isDir;
  }

  private selectedIsOthers(): boolean {
    return this.vm.selectedTile !== null && this.vm.selectedTile.isOthers;
  }

  private handlePrimaryAction(): void {
    const tile: TreemapTile | null = this.vm.selectedTile;
    if (tile === null || tile.isOthers) {
      return;
    }
    if (tile.isDir) {
      this.vm.setRootPath(tile.path, TREEMAP_ANIM_ZOOM_IN);
    } else {
      this.openTile(tile);
    }
  }

  private handleSecondaryAction(): void {
    const tile: TreemapTile | null = this.vm.selectedTile;
    if (tile === null || tile.isOthers) {
      return;
    }
    if (tile.isDir) {
      this.openTile(tile);
    } else {
      this.copyTilePath(tile);
    }
  }

  /**
   * 选中详情区：严禁通过 @Builder 参数按值传入 tile/字符串（ArkUI V2 下不会随 @Trace 变化刷新），
   * 所有动态字段必须在内部直接读取响应式 this.vm.selectedTile。
   */
  @Builder
  private selectedContent() {
    Column({ space: AppSpace.sm }) {
      Text(this.selectedName())
        .fontSize(AppText.body)
        .fontWeight(FontWeight.Medium)
        .fontColor(AppColor.textPrimary)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(this.selectedPath())
        .fontSize(AppText.micro)
        .fontColor(AppColor.textTertiary)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(formatSize(this.selectedBytes()))
        .fontSize(AppText.title)
        .fontWeight(FontWeight.Bold)
        .fontColor(AppColor.textEmphasize)
        .maxLines(1)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)

    this.mixBar()

    // 272vp 面板放不下四列，改成 2×2 网格；每格直接读响应式状态，切换选中实时刷新。
    Column({ space: AppSpace.sm }) {
      Row({ space: AppSpace.sm }) {
        Column({ space: 2 }) {
          Text(`${this.share(this.selectedBytes()).toFixed(1)}%`)
            .fontSize(AppText.body)
            .fontColor(AppColor.textEmphasize)
            .maxLines(1)
          Text('占当前视图')
            .fontSize(AppText.micro)
            .fontColor(AppColor.textTertiary)
            .maxLines(1)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Column({ space: 2 }) {
          Text(`${this.selectedFiles()}`)
            .fontSize(AppText.body)
            .fontColor(AppColor.textEmphasize)
            .maxLines(1)
          Text('文件数')
            .fontSize(AppText.micro)
            .fontColor(AppColor.textTertiary)
            .maxLines(1)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')

      Row({ space: AppSpace.sm }) {
        Column({ space: 2 }) {
          Text(TreemapPalette.label(this.selectedKind()))
            .fontSize(AppText.body)
            .fontColor(AppColor.textEmphasize)
            .maxLines(1)
          Text('主要类型')
            .fontSize(AppText.micro)
            .fontColor(AppColor.textTertiary)
            .maxLines(1)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Column({ space: 2 }) {
          Text(this.selectedIsOthers() ? '其余' : (this.selectedIsDir() ? '目录' : '文件'))
            .fontSize(AppText.body)
            .fontColor(AppColor.textEmphasize)
            .maxLines(1)
          Text('节点类型')
            .fontSize(AppText.micro)
            .fontColor(AppColor.textTertiary)
            .maxLines(1)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
    }
    .width('100%')
    .padding({ top: AppSpace.xs, bottom: AppSpace.xs })

    if (!this.selectedIsOthers()) {
      Row({ space: AppSpace.sm }) {
        Row() {
          Text(this.selectedIsDir() ? '进入目录' : '打开文件')
            .fontSize(AppText.caption)
            .fontColor(AppColor.textOnBrand)
            .maxLines(1)
        }
        .layoutWeight(1)
        .height(34)
        .borderRadius(AppRadius.pill)
        .backgroundColor(AppColor.brand)
        .justifyContent(FlexAlign.Center)
        .onClick(() => {
          this.onInteract();
          this.handlePrimaryAction();
        })

        Row() {
          Text(this.selectedIsDir() ? '打开目录' : '复制路径')
            .fontSize(AppText.caption)
            .fontColor(AppColor.textPrimary)
            .maxLines(1)
        }
        .layoutWeight(1)
        .height(34)
        .borderRadius(AppRadius.pill)
        .backgroundColor(AppColor.subtleSurface)
        .border({ width: 0.6, color: AppColor.cardBorder })
        .justifyContent(FlexAlign.Center)
        .onClick(() => {
          this.onInteract();
          this.handleSecondaryAction();
        })
      }
      .width('100%')

      if (this.selectedIsDir()) {
        Row({ space: 6 }) {
          SymbolGlyph($r('sys.symbol.magnifyingglass'))
            .fontSize(13)
            .fontColor([AppColor.iconSecondary])
          Text('在列表中查看此目录')
            .fontSize(AppText.caption)
            .fontColor(AppColor.textPrimary)
            .maxLines(1)
        }
        .width('100%')
        .height(32)
        .borderRadius(9)
        .backgroundColor(AppColor.subtleSurface)
        .border({ width: 0.5, color: AppColor.cardBorder })
        .justifyContent(FlexAlign.Center)
        .hoverEffect(HoverEffect.Highlight)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
        .onClick(() => {
          const path: string = this.selectedPath();
          if (path.length > 0) {
            this.onInteract();
            this.onSearchInDir(path);
          }
        })
      }

      Row({ space: 6 }) {
        SymbolGlyph($r('sys.symbol.trash'))
          .fontSize(13)
          .fontColor([AppColor.danger])
        Text('删除')
          .fontSize(AppText.caption)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppColor.danger)
          .maxLines(1)
      }
      .width('100%')
      .height(32)
      .borderRadius(9)
      .backgroundColor(AppColor.subtleSurface)
      .border({ width: 0.5, color: AppColor.cardBorder })
      .justifyContent(FlexAlign.Center)
      .hoverEffect(HoverEffect.Highlight)
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
      .onClick(() => {
        const tile: TreemapTile | null = this.vm.selectedTile;
        if (tile !== null && !tile.isOthers) {
          this.onInteract();
          this.onRequestDeleteTile(tile);
        }
      })
    }
  }

  build() {
    Column({ space: AppSpace.md }) {
      if (this.vm.calibrating) {
        Column({ space: 4 }) {
          Text('正在后台统计文件大小，分布将自动更新')
            .fontSize(AppText.micro)
            .fontColor(AppColor.textSecondary)
            .maxLines(2)
          Text('按文件数预览')
            .fontSize(AppText.micro)
            .fontColor(AppColor.textEmphasize)
            .onClick(() => {
              this.vm.setMetric(1);
            })
        }
        .width('100%')
        .padding({ top: AppSpace.xs, bottom: AppSpace.xs })
        .alignItems(HorizontalAlign.Start)
      }

      if (this.vm.selectedTile !== null) {
        this.selectedContent()
      } else {
        Column({ space: AppSpace.xs }) {
          Text('未选中项目')
            .fontSize(AppText.body)
            .fontColor(AppColor.textSecondary)
          Text('单击左侧方块查看详情，双击目录进入查看')
            .fontSize(AppText.micro)
            .fontColor(AppColor.textTertiary)
            .maxLines(2)
        }
        .width('100%')
        .padding({ top: AppSpace.xs, bottom: AppSpace.xs })
        .alignItems(HorizontalAlign.Start)
      }

      Divider().strokeWidth(0.5).color(AppColor.divider)

      Column({ space: 2 }) {
        Text(`Top ${this.vm.topChildren.length} 子项`)
          .fontSize(AppText.caption)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppColor.textTertiary)
          .width('100%')
          .padding({ bottom: AppSpace.xs })
        ForEach(this.vm.topChildren, (item: TreemapTopItem) => {
          this.topItemRow(item)
        }, (item: TreemapTopItem): string => item.path)
      }
      .width('100%')
      .layoutWeight(1)
    }
    .width(PANEL_WIDTH)
    .height('100%')
    .padding(AppSpace.lg)
    .backgroundColor(AppColor.surface)
    .border({ width: { left: 0.5 }, color: { left: AppColor.cardBorder } })
    .onHover((isHover: boolean) => {
      if (isHover) {
        this.onInteract();
      }
    })
  }
}
