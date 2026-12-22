import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from '../common/constants/AppConfig';
import { SORT_MTIME, SORT_NAME, SORT_SIZE } from '../common/constants/SearchKinds';
import { AppColor, AppSpace, AppText } from '../common/theme/AppTheme';
import { ResultItem } from '../data/model/ResultItem';
import { FileActionService } from '../data/service/FileActionService';
import { SimilarListModel } from '../domain/SimilarListModel';
import { SearchViewModel } from '../viewmodel/SearchViewModel';
import lazy { ResultContextMenu } from './ResultContextMenu';
import { ResultRow } from './ResultRow';

const VISIBLE_GUESS: number = 18;

/**
 * 中间卡片式高密度结果列表：
 * - 表头左侧用 HDS 轻胶囊 Tag 展示「匹配 n 项 · 显示 n · 搜索时间 n ms」（替代冗余「名称·位置」）；
 * - 虚拟滚动 Repeat + maintainVisibleContentPosition + 视口水合；
 * - 单击立刻选中联动右侧预览栏，双击直接打开。
 */
@ComponentV2
export struct ResultList {
  @Require @Param vm: SearchViewModel;
  @Require @Param listScroller: Scroller;
  /** 相似结果独立 List 的 Scroller：键盘选中相似项时只滚动它，避免主列表错位滚动。 */
  @Require @Param similarScroller: Scroller;
  @Param scrollResetToken: number = 0;
  @Event onRequestAuth: () => void = (): void => {};
  @Event onRowInteract: () => void = (): void => {};
  @Event onRequestDelete: (item: ResultItem) => void = (_item: ResultItem): void => {};
  @Event onBatchCopy: (items: ResultItem[]) => void = (_items: ResultItem[]): void => {};
  @Event onBatchDelete: (items: ResultItem[]) => void = (_items: ResultItem[]): void => {};

  @Local hoveredIndex: number = -1;
  @Local hoveredCol: number = -1;
  @Local sortPulseSeq: number = 0;
  @Local contextMenuPath: string = '';
  @Local menuOpen: boolean = false;
  @Local menuAnchorX: number = 0;
  @Local menuAnchorY: number = 0;
  @Local menuTarget: ResultItem | null = null;
  @Local menuBatchSnapshot: ResultItem[] = [];
  private listOriginX: number = 0;
  private listOriginY: number = 0;
  private scrollResetTimer: number = -1;

  aboutToDisappear(): void {
    this.menuOpen = false;
    this.contextMenuPath = '';
    if (this.scrollResetTimer >= 0) {
      clearTimeout(this.scrollResetTimer);
      this.scrollResetTimer = -1;
    }
  }

  private showToast(msg: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({
        message: msg,
        duration: 1600,
      });
    } catch (_err) {
      // ignore
    }
  }

  private async openTarget(target: ResultItem): Promise<void> {
    if (target.failed || !FileActionService.fileExists(target.path)) {
      this.showToast(target.isFolder ? '文件夹不存在，可能已被移动或删除' : '文件不存在，可能已被移动或删除');
      return;
    }
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.openFile(context, target.path, target.isFolder);
    if (!ok) {
      this.showToast(target.isFolder ? '打开文件夹失败' : '未找到可打开此文件的应用');
    }
  }

  private async previewTarget(target: ResultItem): Promise<void> {
    if (target.isFolder) {
      return;
    }
    if (target.failed || !FileActionService.fileExists(target.path)) {
      this.showToast('文件不存在，可能已被移动或删除');
      return;
    }
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.previewFile(context, target.path, target.hit.name);
    if (!ok) {
      this.showToast('该文件类型暂不支持系统快速预览');
    }
  }

  private async locateTarget(target: ResultItem): Promise<void> {
    if (target.failed || !FileActionService.fileExists(target.path)) {
      this.showToast(target.isFolder ? '文件夹不存在，可能已被移动或删除' : '文件不存在，可能已被移动或删除');
      return;
    }
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.locateParent(context, target.path, target.isFolder);
    if (!ok) {
      this.showToast('打开所在目录失败');
    }
  }

  private async copyFileTarget(target: ResultItem): Promise<void> {
    const msg: string = await FileActionService.copyFileWithMessage(target.path, target.isFolder, target.failed);
    this.showToast(msg);
  }

  private async copyPathTarget(target: ResultItem): Promise<void> {
    const ok: boolean = await FileActionService.copyPath(target.path);
    this.showToast(ok ? '已复制文件路径' : '复制路径失败');
  }

  private async shareTarget(target: ResultItem): Promise<void> {
    if (target.isFolder) {
      return;
    }
    if (target.failed || !FileActionService.fileExists(target.path)) {
      this.showToast('文件不存在，可能已被移动或删除');
      return;
    }
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await FileActionService.shareFile(context, target.path, target.hit.name);
    if (!ok) {
      this.showToast('拉起系统分享失败');
    }
  }

  /** 列表级单右键菜单打开入口：冻结目标项与多选快照，避免每行各自挂载 bindContextMenu 吃掉数 MB C++ 堆。 */
  private openContextMenu(target: ResultItem, windowX: number, windowY: number): void {
    this.onRowInteract();
    const keepBatch: boolean = this.vm.isPathSelected(target.path) && this.vm.selectedItems.length > 1;
    if (!keepBatch) {
      this.vm.selectItem(target, false, false);
    }
    this.menuTarget = target;
    this.menuBatchSnapshot = keepBatch ? this.vm.selectedItems.slice() : [];
    this.menuAnchorX = Math.max(0, windowX - this.listOriginX);
    this.menuAnchorY = Math.max(0, windowY - this.listOriginY);
    this.hoveredIndex = -1;
    this.getUIContext().animateTo({
      duration: 160,
      curve: Curve.EaseOut,
    }, () => {
      this.contextMenuPath = target.path;
    });
    this.menuOpen = true;
  }

  private closeContextMenu(): void {
    const wasOpen: boolean = this.menuOpen || this.contextMenuPath.length > 0;
    this.menuOpen = false;
    if (this.contextMenuPath.length > 0) {
      this.getUIContext().animateTo({
        duration: 150,
        curve: Curve.EaseOut,
      }, () => {
        this.contextMenuPath = '';
      });
    }
    if (wasOpen) {
      this.refocusWorkspaceAfterMenu();
    }
  }

  @Builder
  private sharedContextMenu() {
    if (this.menuTarget !== null) {
      ResultContextMenu({
        isFolder: this.menuTarget.isFolder,
        batchCount: this.menuBatchSnapshot.length,
        onOpen: () => {
          const t: ResultItem | null = this.menuTarget;
          this.closeContextMenu();
          if (t !== null) {
            this.openTarget(t);
          }
        },
        onPreview: () => {
          const t: ResultItem | null = this.menuTarget;
          this.closeContextMenu();
          if (t !== null) {
            this.previewTarget(t);
          }
        },
        onLocate: () => {
          const t: ResultItem | null = this.menuTarget;
          this.closeContextMenu();
          if (t !== null) {
            this.locateTarget(t);
          }
        },
        onCopyFile: () => {
          const t: ResultItem | null = this.menuTarget;
          this.closeContextMenu();
          if (t !== null) {
            this.copyFileTarget(t);
          }
        },
        onCopyPath: () => {
          const t: ResultItem | null = this.menuTarget;
          this.closeContextMenu();
          if (t !== null) {
            this.copyPathTarget(t);
          }
        },
        onShare: () => {
          const t: ResultItem | null = this.menuTarget;
          this.closeContextMenu();
          if (t !== null) {
            this.shareTarget(t);
          }
        },
        onDelete: () => {
          const t: ResultItem | null = this.menuTarget;
          this.closeContextMenu();
          if (t !== null) {
            this.onRequestDelete(t);
          }
        },
        onBatchCopy: () => {
          const batch: ResultItem[] = this.menuBatchSnapshot.slice();
          this.closeContextMenu();
          if (batch.length > 0) {
            this.onBatchCopy(batch);
          }
        },
        onBatchDelete: () => {
          const batch: ResultItem[] = this.menuBatchSnapshot.slice();
          this.closeContextMenu();
          if (batch.length > 0) {
            this.onBatchDelete(batch);
          }
        },
      })
    }
  }

  private scrollListsToTop(): void {
    try {
      this.listScroller.scrollToIndex(0);
    } catch (err) {
      const e = err as BusinessError;
      hilog.debug(LOG_DOMAIN, LOG_TAG, `scroll reset skipped: ${e.code}`);
    }
    try {
      // 相似结果是独立 List：也回到顶部（未展开/未挂载时忽略异常）。
      this.similarScroller.scrollToIndex(0);
    } catch (err) {
      const e = err as BusinessError;
      hilog.debug(LOG_DOMAIN, LOG_TAG, `similar scroll reset skipped: ${e.code}`);
    }
  }

  @Monitor('scrollResetToken')
  onScrollReset(): void {
    this.hoveredIndex = -1;
    this.menuOpen = false;
    this.contextMenuPath = '';
    this.scrollListsToTop();
    // 延迟一帧再置顶一次：确保 Repeat 完成新数组布局后视口稳稳回到第 0 项，不会停在旧锚点。
    if (this.scrollResetTimer >= 0) {
      clearTimeout(this.scrollResetTimer);
    }
    this.scrollResetTimer = setTimeout((): void => {
      this.scrollResetTimer = -1;
      this.scrollListsToTop();
    }, 16) as number;
    // 列表已在 index 0 时 scrollToIndex(0) 不会触发 onScrollIndex，这里主动水合新首屏。
    this.vm.hydrateVisible(0, VISIBLE_GUESS);
    this.vm.hydrateSimilarVisible(0, VISIBLE_GUESS);
  }

  /** 仅 collapsed/expanded 的「相似结果」折叠头可交互；auto_fallback 是系统自动兜底提示，不响应展开/收起。 */
  private isSimilarHeaderInteractive(): boolean {
    return SimilarListModel.isHeaderInteractive(this.vm.similarState);
  }

  /** 右键菜单关闭后把焦点交还工作台锚点（P1-10）：保证后续 ↑↓/Enter/Space 快捷键继续归属工作台。 */
  private refocusWorkspaceAfterMenu(): void {
    setTimeout((): void => {
      this.onRowInteract();
    }, 50) as number;
  }

  /** 右键菜单打开时的聚光灯压暗判定：多选右键时同属当前多选集合的所有行一起保持高亮。 */
  private isRowDimmedByContextMenu(path: string): boolean {
    if (this.contextMenuPath.length === 0 || path === this.contextMenuPath) {
      return false;
    }
    if (
      this.vm.selectedPaths.length > 1 &&
      this.vm.isPathSelected(this.contextMenuPath) &&
      this.vm.isPathSelected(path)
    ) {
      return false;
    }
    return true;
  }

  /** 判断第 index 行下方的分割线是否应隐藏：自身或下一行处于选中/悬停/右键聚光灯态时同时消隐。 */
  private hideDividerAfter(index: number): boolean {
    if (this.isRowHighlighted(index)) {
      return true;
    }
    return this.isRowHighlighted(index + 1);
  }

  private isRowHighlighted(index: number): boolean {
    if (index < 0 || index >= this.vm.hits.length) {
      return false;
    }
    if (index === this.hoveredIndex && this.contextMenuPath.length === 0) {
      return true;
    }
    const path: string = this.vm.hits[index].path;
    return this.vm.isPathSelected(path) || (this.contextMenuPath.length > 0 && path === this.contextMenuPath);
  }

  private hasActiveFilter(): boolean {
    return this.vm.query.trim().length > 0 || this.vm.hasNonQueryFilters();
  }

  private emptyTitle(): string {
    if (this.vm.selectedCount === 0) {
      return '尚未选择搜索范围';
    }
    if (this.vm.searchError.length > 0 && !this.vm.scanning) {
      return '搜索失败';
    }
    if (this.hasActiveFilter()) {
      return '没有找到匹配的文件';
    }
    if (this.vm.indexedCount === 0) {
      return '所选目录下暂无文件';
    }
    return '没有找到匹配的文件';
  }

  private emptySubtitle(): string {
    if (this.vm.selectedCount === 0) {
      return '请在右上角「范围」中勾选要索引的个人目录';
    }
    if (this.vm.searchError.length > 0 && !this.vm.scanning) {
      return this.vm.searchError.startsWith('搜索失败')
        ? this.vm.searchError
        : `搜索出错：${this.vm.searchError}`;
    }
    if (this.vm.hasNonQueryFilters()) {
      const labels = this.vm.activeFilterLabels();
      if (labels.length > 0) {
        return `当前筛选：${labels.join(' · ')}`;
      }
      return '当前启用了筛选条件，可尝试清除筛选后重搜';
    }
    if (this.hasActiveFilter()) {
      return '试试减少关键词或检查拼写';
    }
    if (this.vm.indexedCount === 0) {
      return '可在右上角「范围」中添加更多目录，或点击左下角刷新重试';
    }
    return '试试调整搜索条件或点击左下角刷新重试';
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {

      if (!this.vm.initialized) {
        // 冷启动检查持久化授权的极短间隙，只给轻柔准备态，绝不闪现「未授权」。
        Column({ space: AppSpace.sm }) {
          LoadingProgress()
            .width(28)
            .height(28)
            .color(AppColor.brand)
          Text('正在准备索引…')
            .fontSize(AppText.caption)
            .fontColor(AppColor.textSecondary)
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (!this.vm.authorized) {
        Column({ space: AppSpace.sm }) {
          Stack() {
            SymbolGlyph($r('sys.symbol.folder'))
              .fontSize(30)
              .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
              .fontColor(['#D97706', '#F59E0B'])
          }
          .width(64)
          .height(64)
          .borderRadius(18)
          .backgroundColor(Color.Transparent)
          .border({ width: 0.8, color: AppColor.cardBorder })

          Text('尚未授权个人目录')
            .fontSize(AppText.section)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColor.textPrimary)
            .margin({ top: AppSpace.xs })

          Text('授权访问个人目录后，即可在本地建立极速文件索引')
            .fontSize(AppText.caption)
            .fontColor(AppColor.textSecondary)

          Row({ space: 6 }) {
            SymbolGlyph($r('sys.symbol.arrow_up_right'))
              .fontSize(14)
              .fontColor([Color.White])
            Text('立即授权')
              .fontSize(AppText.body)
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
          }
          .height(36)
          .padding({ left: 20, right: 20 })
          .margin({ top: AppSpace.sm })
          .borderRadius(18)
          .linearGradient({
            direction: GradientDirection.Bottom,
            colors: [['#3B82F6', 0.0], ['#2563EB', 1.0]],
          })
          .shadow({ radius: 6, color: 'rgba(37, 99, 235, 0.14)', offsetY: 2 })
          .hoverEffect(HoverEffect.Highlight)
          .onClick(() => {
            this.onRequestAuth();
          })
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.vm.selectedCount === 0) {
        Column({ space: AppSpace.sm }) {
          Stack() {
            SymbolGlyph($r('sys.symbol.folder'))
              .fontSize(26)
              .fontColor([AppColor.iconSecondary])
          }
          .width(60)
          .height(60)
          .borderRadius(30)
          .backgroundColor(AppColor.fill)

          Text(this.emptyTitle())
            .fontSize(AppText.section)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColor.textPrimary)
            .margin({ top: AppSpace.xs })

          Text(this.emptySubtitle())
            .fontSize(AppText.caption)
            .fontColor(AppColor.textSecondary)
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.vm.scanning && this.vm.resultCount === 0) {
        Column({ space: AppSpace.sm }) {
          LoadingProgress()
            .width(30)
            .height(30)
            .color(AppColor.brand)

          Text('正在扫描文件…')
            .fontSize(AppText.section)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColor.textPrimary)
            .margin({ top: AppSpace.xs })

          Text('扫描完成后将自动呈现结果')
            .fontSize(AppText.caption)
            .fontColor(AppColor.textSecondary)
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.vm.resultCount === 0 && this.vm.similarState !== 'auto_fallback') {
        Column({ space: AppSpace.sm }) {
          Stack() {
            SymbolGlyph(this.vm.selectedCount === 0 || (!this.hasActiveFilter() && this.vm.indexedCount === 0)
              ? $r('sys.symbol.folder')
              : $r('sys.symbol.magnifyingglass'))
              .fontSize(26)
              .fontColor([AppColor.iconSecondary])
          }
          .width(60)
          .height(60)
          .borderRadius(30)
          .backgroundColor(AppColor.fill)

          Text(this.emptyTitle())
            .fontSize(AppText.section)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColor.textPrimary)
            .margin({ top: AppSpace.xs })

          Text(this.emptySubtitle())
            .fontSize(AppText.caption)
            .fontColor(AppColor.textSecondary)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .textAlign(TextAlign.Center)
            .constraintSize({ maxWidth: 360 })

          if (this.vm.hasNonQueryFilters()) {
            Row({ space: 6 }) {
              SymbolGlyph($r('sys.symbol.magnifyingglass'))
                .fontSize(13)
                .fontColor([AppColor.textEmphasize])
              Text(this.vm.query.trim().length > 0 ? '在全部文件中搜索' : '清除全部筛选')
                .fontSize(AppText.caption)
                .fontWeight(FontWeight.Medium)
                .fontColor(AppColor.textEmphasize)
            }
            .height(32)
            .padding({ left: 14, right: 14 })
            .margin({ top: AppSpace.xs })
            .borderRadius(16)
            .backgroundColor(AppColor.select)
            .border({ width: 0.6, color: AppColor.glassBorder })
            .hoverEffect(HoverEffect.Highlight)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
            .onClick(() => {
              this.vm.clearAllFiltersKeepQuery();
            })
          }

          // P3-04：0 命中空态同样提示「元数据校准中」——带 size:/dm: 条件的查询在校准完成前可能暂时无结果。
          if (this.vm.queryCalibratingHint) {
            Row({ space: 6 }) {
              SymbolGlyph($r('sys.symbol.info_circle'))
                .fontSize(13)
                .fontColor([AppColor.iconEmphasize])
              Text('文件大小与修改时间正在后台校准，筛选结果将自动更新…')
                .fontSize(AppText.caption)
                .fontColor(AppColor.textSecondary)
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .constraintSize({ maxWidth: 380 })
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .margin({ top: AppSpace.xs })
            .borderRadius(12)
            .backgroundColor(AppColor.select)
            .border({ width: 0.5, color: AppColor.selectBorder })
          }
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        if (this.vm.queryCalibratingHint) {
          Row({ space: 6 }) {
            SymbolGlyph($r('sys.symbol.info_circle'))
              .fontSize(13)
              .fontColor([AppColor.iconEmphasize])
            Text('文件大小与修改时间正在后台校准，筛选结果将自动更新…')
              .fontSize(AppText.caption)
              .fontColor(AppColor.textSecondary)
          }
          .width('100%')
          .height(28)
          .padding({ left: AppSpace.lg, right: AppSpace.lg })
          .backgroundColor(AppColor.select)
        }

        // Everything 风格紧凑三列表头：名称（左）— 大小（右）| 修改日期（左）；无底线，悬停纯文字/图标提亮
        if (this.vm.hits.length > 0) {
          Row() {
            // 名称列（左对齐）
            Row({ space: 6 }) {
              SymbolGlyph($r('sys.symbol.textformat'))
                .fontSize(14)
                .renderingStrategy(
                  this.vm.sortOrder.field === SORT_NAME
                    ? SymbolRenderingStrategy.MULTIPLE_COLOR
                    : SymbolRenderingStrategy.SINGLE
                )
                .fontColor(
                  this.vm.sortOrder.field === SORT_NAME
                    ? ['#0A59F7', '#60A5FA']
                    : [this.hoveredCol === SORT_NAME ? AppColor.iconPrimary : AppColor.iconSecondary]
                )
                .symbolEffect(
                  new BounceSymbolEffect(EffectScope.WHOLE, EffectDirection.UP),
                  this.vm.sortOrder.field === SORT_NAME ? this.sortPulseSeq : 0
                )
                .animation({ duration: 140, curve: Curve.EaseOut })
              Text('名称')
                .fontSize(13)
                .fontWeight(this.vm.sortOrder.field === SORT_NAME ? FontWeight.Medium : FontWeight.Regular)
                .fontColor(
                  this.vm.sortOrder.field === SORT_NAME
                    ? AppColor.textEmphasize
                    : (this.hoveredCol === SORT_NAME ? AppColor.textPrimary : AppColor.textSecondary)
                )
                .animation({ duration: 140, curve: Curve.EaseOut })
            }
            .layoutWeight(1)
            .height('100%')
            .padding({ left: 4, right: 10 })
            .justifyContent(FlexAlign.Start)
            .alignItems(VerticalAlign.Center)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
            .onHover((isHover: boolean) => {
              if (isHover) {
                this.hoveredCol = SORT_NAME;
              } else if (this.hoveredCol === SORT_NAME) {
                this.hoveredCol = -1;
              }
            })
            .onClick(() => {
              this.onRowInteract();
              this.sortPulseSeq += 1;
              this.vm.onSortChanged(SORT_NAME);
            })

            Divider()
              .vertical(true)
              .height(14)
              .strokeWidth(0.5)
              .color(AppColor.divider)

            // 大小列（右对齐，紧贴右侧修改日期列，78vp 与数据列精确一致）
            Row({ space: 5 }) {
              SymbolGlyph($r('sys.symbol.externaldrive'))
                .fontSize(14)
                .renderingStrategy(
                  this.vm.sortOrder.field === SORT_SIZE
                    ? SymbolRenderingStrategy.MULTIPLE_COLOR
                    : SymbolRenderingStrategy.SINGLE
                )
                .fontColor(
                  this.vm.sortOrder.field === SORT_SIZE
                    ? ['#0A59F7', '#60A5FA']
                    : [this.hoveredCol === SORT_SIZE ? AppColor.iconPrimary : AppColor.iconSecondary]
                )
                .symbolEffect(
                  new BounceSymbolEffect(EffectScope.WHOLE, EffectDirection.UP),
                  this.vm.sortOrder.field === SORT_SIZE ? this.sortPulseSeq : 0
                )
                .animation({ duration: 140, curve: Curve.EaseOut })
              Text('大小')
                .fontSize(13)
                .fontWeight(this.vm.sortOrder.field === SORT_SIZE ? FontWeight.Medium : FontWeight.Regular)
                .fontColor(
                  this.vm.sortOrder.field === SORT_SIZE
                    ? AppColor.textEmphasize
                    : (this.hoveredCol === SORT_SIZE ? AppColor.textPrimary : AppColor.textSecondary)
                )
                .animation({ duration: 140, curve: Curve.EaseOut })
            }
            .width(78)
            .height('100%')
            .padding({ left: 4, right: 10 })
            .justifyContent(FlexAlign.End)
            .alignItems(VerticalAlign.Center)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
            .onHover((isHover: boolean) => {
              if (isHover) {
                this.hoveredCol = SORT_SIZE;
              } else if (this.hoveredCol === SORT_SIZE) {
                this.hoveredCol = -1;
              }
            })
            .onClick(() => {
              this.onRowInteract();
              this.sortPulseSeq += 1;
              this.vm.onSortChanged(SORT_SIZE);
            })

            Divider()
              .vertical(true)
              .height(14)
              .strokeWidth(0.5)
              .color(AppColor.divider)

            // 修改日期列（左对齐，与左侧大小列紧凑挨在一起，104vp 与数据列精确一致）
            Row({ space: 5 }) {
              SymbolGlyph($r('sys.symbol.calendar'))
                .fontSize(14)
                .renderingStrategy(
                  this.vm.sortOrder.field === SORT_MTIME
                    ? SymbolRenderingStrategy.MULTIPLE_COLOR
                    : SymbolRenderingStrategy.SINGLE
                )
                .fontColor(
                  this.vm.sortOrder.field === SORT_MTIME
                    ? ['#0A59F7', '#60A5FA']
                    : [this.hoveredCol === SORT_MTIME ? AppColor.iconPrimary : AppColor.iconSecondary]
                )
                .symbolEffect(
                  new BounceSymbolEffect(EffectScope.WHOLE, EffectDirection.UP),
                  this.vm.sortOrder.field === SORT_MTIME ? this.sortPulseSeq : 0
                )
                .animation({ duration: 140, curve: Curve.EaseOut })
              Text('修改日期')
                .fontSize(13)
                .fontWeight(this.vm.sortOrder.field === SORT_MTIME ? FontWeight.Medium : FontWeight.Regular)
                .fontColor(
                  this.vm.sortOrder.field === SORT_MTIME
                    ? AppColor.textEmphasize
                    : (this.hoveredCol === SORT_MTIME ? AppColor.textPrimary : AppColor.textSecondary)
                )
                .animation({ duration: 140, curve: Curve.EaseOut })
            }
            .width(104)
            .height('100%')
            .padding({ left: 10, right: 2 })
            .justifyContent(FlexAlign.Start)
            .alignItems(VerticalAlign.Center)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
            .onHover((isHover: boolean) => {
              if (isHover) {
                this.hoveredCol = SORT_MTIME;
              } else if (this.hoveredCol === SORT_MTIME) {
                this.hoveredCol = -1;
              }
            })
            .onClick(() => {
              this.onRowInteract();
              this.sortPulseSeq += 1;
              this.vm.onSortChanged(SORT_MTIME);
            })
          }
          .width('100%')
          .height(34)
          .padding({ left: 16, right: 12, top: 2 })
          .alignItems(VerticalAlign.Center)
        }

        // ADR-005 约束：主列表 List 内仅包含唯一 Repeat，绝不混用 ListItem/ForEach。
        if (this.vm.hits.length > 0) {
          List({ scroller: this.listScroller }) {
            Repeat<ResultItem>(this.vm.hits)
              .each((ri: RepeatItem<ResultItem>) => {
                ListItem() {
                  ResultRow({
                    item: ri.item,
                    selected: this.vm.isPathSelected(ri.item.path),
                    hideDivider: this.hideDividerAfter(ri.index),
                    contextMenuFocused: this.contextMenuPath.length > 0 && ri.item.path === this.contextMenuPath,
                    contextMenuDimmed: this.isRowDimmedByContextMenu(ri.item.path),
                    rowIndex: ri.index,
                    animBatch: this.vm.animBatch,
                    animBatchAt: this.vm.animBatchAt,
                    onSelect: (ctrl: boolean, shift: boolean) => {
                      this.onRowInteract();
                      this.vm.selectItem(ri.item, ctrl, shift);
                    },
                    onHoverChanged: (hovered: boolean) => {
                      if (hovered) {
                        this.hoveredIndex = ri.index;
                      } else if (this.hoveredIndex === ri.index) {
                        this.hoveredIndex = -1;
                      }
                    },
                    onRightClick: (target: ResultItem, windowX: number, windowY: number) => {
                      this.openContextMenu(target, windowX, windowY);
                    },
                  })
                }
              })
              .key((item: ResultItem): string => item.path)
              .virtualScroll()
          }
          .width('100%')
          .layoutWeight(1)
          .padding({ top: 4, bottom: 4 })
          .onHover((isHover: boolean) => {
            if (!isHover) {
              this.hoveredIndex = -1;
            }
          })
          .onScrollIndex((start: number, end: number) => {
            this.vm.hydrateVisible(start, end);
          })
          .onAppear(() => {
            this.vm.hydrateVisible(0, VISIBLE_GUESS);
          })
        }

        // 仅在主结果为 0 时自动兜底展示相似结果（正常搜到结果时不再显示「相似结果」折叠条）
        if (this.vm.similarState === 'auto_fallback') {
          Column() {
            Row({ space: 8 }) {
              SymbolGlyph($r('sys.symbol.info_circle'))
                .fontSize(13)
                .fontColor([AppColor.iconSecondary])
              Text(
                this.vm.similarLoading
                  ? '正在查找相似结果…'
                  : `未找到完全匹配，以下为相似结果（${this.vm.similarHits.length} 项）`
              )
                .fontSize(AppText.caption)
                .fontColor(AppColor.textSecondary)
            }
            .width('100%')
            .height(36)
            .padding({ left: AppSpace.lg, right: AppSpace.lg })
            .accessibilityText('相似结果提示')

            if (SimilarListModel.showsSimilarHits(this.vm.similarState, this.vm.similarHits.length)) {
              List({ scroller: this.similarScroller }) {
                ForEach(this.vm.similarHits, (simItem: ResultItem, simIdx: number) => {
                  ListItem() {
                    ResultRow({
                      item: simItem,
                      selected: this.vm.isPathSelected(simItem.path),
                      hideDivider: simIdx === this.vm.similarHits.length - 1,
                      contextMenuFocused: this.contextMenuPath.length > 0 && simItem.path === this.contextMenuPath,
                      contextMenuDimmed: this.isRowDimmedByContextMenu(simItem.path),
                      rowIndex: this.vm.hits.length + 1 + simIdx,
                      animBatch: this.vm.animBatch,
                      animBatchAt: this.vm.animBatchAt,
                      onSelect: (ctrl: boolean, shift: boolean) => {
                        this.onRowInteract();
                        this.vm.selectItem(simItem, ctrl, shift);
                      },
                      onHoverChanged: (_hovered: boolean) => {},
                      onRightClick: (target: ResultItem, windowX: number, windowY: number) => {
                        this.openContextMenu(target, windowX, windowY);
                      },
                    })
                  }
                }, (item: ResultItem): string => `sim:${item.path}`)
              }
              .width('100%')
              .layoutWeight(this.vm.hits.length === 0 ? 1 : 0)
              .constraintSize(this.vm.hits.length > 0 ? { maxHeight: 240 } : {})
              .padding({ bottom: 4 })
              .onScrollIndex((start: number, end: number) => {
                this.vm.hydrateSimilarVisible(start, end);
              })
              .onAppear(() => {
                this.vm.hydrateSimilarVisible(0, VISIBLE_GUESS);
              })
            }
          }
          .width('100%')
          .layoutWeight(this.vm.hits.length === 0 ? 1 : 0)
        }

        // 仅多选态临时浮现极简取消条（无分割线）；常态列表直接通底，匹配数已移至顶栏搜索框内
        if (this.vm.selectedPaths.length > 1) {
          Row({ space: 10 }) {
            Text(`已选 ${this.vm.selectedPaths.length} 项`)
              .fontSize(AppText.micro)
              .fontWeight(FontWeight.Medium)
              .fontColor(AppColor.textEmphasize)
            Text('取消多选')
              .fontSize(AppText.micro)
              .fontColor(AppColor.textSecondary)
              .hoverEffect(HoverEffect.Highlight)
              .onClick(() => {
                this.vm.clearMultiSelect();
              })
          }
          .width('100%')
          .height(28)
          .padding({ left: 20, right: 20 })
          .alignItems(VerticalAlign.Center)
        }
      }
      }
      .width('100%')
      .height('100%')

      // 列表级单一右键菜单锚点：按鼠标窗口坐标定位，避免 20~50 行各自挂载 bindContextMenu 占掉数 MB C++ 堆。
      Row()
        .width(1)
        .height(1)
        .hitTestBehavior(HitTestMode.None)
        .position({ x: this.menuAnchorX, y: this.menuAnchorY })
        .bindContextMenu(this.menuOpen, this.sharedContextMenu, {
          placement: Placement.BottomLeft,
          borderRadius: 12,
          onDisappear: () => {
            this.closeContextMenu();
          },
        })
    }
    .width('100%')
    .layoutWeight(1)
    .backgroundColor(AppColor.surface)
    .onAreaChange((_oldVal: Area, newVal: Area) => {
      this.listOriginX = Number(newVal.globalPosition.x ?? 0);
      this.listOriginY = Number(newVal.globalPosition.y ?? 0);
    })
  }
}
