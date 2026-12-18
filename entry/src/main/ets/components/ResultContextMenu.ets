import { AppColor, AppSpace } from '../common/theme/AppTheme';

const KEY_OPEN: string = 'open';
const KEY_PREVIEW: string = 'preview';
const KEY_LOCATE: string = 'locate';
const KEY_COPY_FILE: string = 'copy_file';
const KEY_COPY_PATH: string = 'copy_path';
const KEY_SHARE: string = 'share';
const KEY_DELETE: string = 'delete';
const KEY_BATCH_COPY: string = 'batch_copy';
const KEY_BATCH_DELETE: string = 'batch_delete';

/** 菜单项固定尺寸常量，用于零测量精确驱动底层滑动胶囊的纵向位移。 */
const ITEM_HEIGHT: number = 34;
const ITEM_GAP: number = 1;
const DIVIDER_BLOCK_HEIGHT: number = 7;

/**
 * 搜索结果行自定义右键菜单：
 * - 全套单色语义 SymbolGlyph，色调克制统一（默认 iconSecondary，悬停提亮为 iconPrimary）；
 * - 底层独立中性磨砂玻璃高亮胶囊随悬停项 85ms 阻尼滑动，首次移入原地淡入不乱飞；
 * - 点击选项立即关闭菜单并执行对应动作，干脆利落不拖沓。
 */
@ComponentV2
export struct ResultContextMenu {
  @Param isFolder: boolean = false;
  /**
   * 能力开关（P2-22）：Treemap 是只读分析视图，不提供「复制文件」与「删除」，
   * 由调用方显式关掉当项而不是渲染一个点击无动作的死菜单项；默认 true 保持列表菜单行为不变。
   */
  @Param allowFileCopy: boolean = true;
  @Param allowDelete: boolean = true;
  @Param allowShare: boolean = true;
  /** 多选批量模式：> 1 时仅展示「批量复制 N 项」与「批量删除 N 项」。 */
  @Param batchCount: number = 0;
  @Event onOpen: () => void = (): void => {};
  @Event onPreview: () => void = (): void => {};
  @Event onLocate: () => void = (): void => {};
  @Event onCopyFile: () => void = (): void => {};
  @Event onCopyPath: () => void = (): void => {};
  @Event onShare: () => void = (): void => {};
  @Event onDelete: () => void = (): void => {};
  @Event onBatchCopy: () => void = (): void => {};
  @Event onBatchDelete: () => void = (): void => {};

  @Local hoveredKey: string = '';
  @Local pillY: number = 0;
  @Local pillVisible: boolean = false;

  private triggered: boolean = false;

  /** 菜单按「主操作 / 定位与复制 / 分享与删除」三组排布，空组整组省略；组间有分隔线与间距。 */
  private hasDangerGroup(): boolean {
    return (!this.isFolder && this.allowShare) || this.allowDelete;
  }

  /**
   * 根据能力开关动态计算各选项的纵向坐标，避免运行时测量抖动。
   * 必须与 build() 中的渲染顺序严格一致（隐藏项不占位、空组不画分隔线）。
   */
  private offsetYOf(key: string): number {
    if (this.batchCount > 1) {
      if (key === KEY_BATCH_COPY) {
        return 0;
      }
      if (key === KEY_BATCH_DELETE) {
        return ITEM_HEIGHT + ITEM_GAP + DIVIDER_BLOCK_HEIGHT + ITEM_GAP;
      }
      return 0;
    }
    const groups: string[][] = [];
    const primary: string[] = [KEY_OPEN];
    if (!this.isFolder) {
      primary.push(KEY_PREVIEW);
    }
    groups.push(primary);
    const secondary: string[] = [];
    if (!this.isFolder) {
      secondary.push(KEY_LOCATE);
    }
    if (this.allowFileCopy) {
      secondary.push(KEY_COPY_FILE);
    }
    secondary.push(KEY_COPY_PATH);
    groups.push(secondary);
    if (this.hasDangerGroup()) {
      const danger: string[] = [];
      if (!this.isFolder && this.allowShare) {
        danger.push(KEY_SHARE);
      }
      if (this.allowDelete) {
        danger.push(KEY_DELETE);
      }
      groups.push(danger);
    }
    const step: number = ITEM_HEIGHT + ITEM_GAP;
    let y: number = 0;
    for (let g: number = 0; g < groups.length; g++) {
      for (const groupKey of groups[g]) {
        if (groupKey === key) {
          return y;
        }
        y += step;
      }
      if (g < groups.length - 1) {
        y += DIVIDER_BLOCK_HEIGHT + ITEM_GAP;
      }
    }
    return 0;
  }

  private movePillTo(key: string): void {
    const targetY: number = this.offsetYOf(key);
    this.hoveredKey = key;
    if (!this.pillVisible) {
      // 首次移入：先定位到目标项再淡入，避免胶囊从顶部飞入。
      this.pillY = targetY;
      this.getUIContext().animateTo({
        duration: 60,
        curve: Curve.EaseOut,
      }, () => {
        this.pillVisible = true;
      });
      return;
    }
    this.getUIContext().animateTo({
      duration: 85,
      curve: Curve.Friction,
    }, () => {
      this.pillY = targetY;
    });
  }

  private hidePill(): void {
    this.hoveredKey = '';
    if (!this.pillVisible) {
      return;
    }
    this.getUIContext().animateTo({
      duration: 65,
      curve: Curve.EaseOut,
    }, () => {
      this.pillVisible = false;
    });
  }

  private triggerAction(action: () => void): void {
    if (this.triggered) {
      return;
    }
    this.triggered = true;
    try {
      this.getUIContext().getContextMenuController().close();
    } catch (_err) {
      // ignore
    }
    action();
  }

  @Builder
  private menuDivider() {
    Row() {
      Divider()
        .strokeWidth(0.5)
        .color(AppColor.divider)
        .width('100%')
    }
    .width('100%')
    .height(DIVIDER_BLOCK_HEIGHT)
    .padding({ left: 8, right: 8 })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private menuActionRow(
    key: string,
    label: string,
    symbol: Resource,
    action: () => void,
    destructive: boolean = false
  ) {
    Row({ space: 10 }) {
      SymbolGlyph(symbol)
        .fontSize(15)
        .fontColor([destructive ? AppColor.danger : (this.hoveredKey === key ? AppColor.iconPrimary : AppColor.iconSecondary)])

      Text(label)
        .fontSize(13)
        .fontWeight(FontWeight.Regular)
        .fontColor(destructive ? AppColor.danger : AppColor.textPrimary)
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .height(ITEM_HEIGHT)
    .padding({ left: 10, right: 10 })
    .borderRadius(8)
    .alignItems(VerticalAlign.Center)
    .onHover((isHover: boolean) => {
      if (this.triggered || !isHover) {
        return;
      }
      this.movePillTo(key);
    })
    .onClick(() => {
      this.triggerAction(action);
    })
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 底层滑动高亮胶囊：半透明冷灰/柔白叠在系统毛玻璃菜单上，保留通透质感
      Row()
        .width('100%')
        .height(ITEM_HEIGHT)
        .borderRadius(8)
        .backgroundColor(AppColor.menuPill)
        .border({
          width: 0.5,
          color: AppColor.glassBorder,
        })
        .shadow({
          radius: 5,
          color: AppColor.cardShadow,
          offsetY: 1,
        })
        .opacity(this.pillVisible ? 1 : 0)
        .translate({ y: this.pillY })
        .hitTestBehavior(HitTestMode.None)

      Column({ space: ITEM_GAP }) {
        if (this.batchCount > 1) {
          this.menuActionRow(
            KEY_BATCH_COPY,
            `批量复制 ${this.batchCount} 项`,
            $r('sys.symbol.doc_text_on_doc_text'),
            () => {
              this.onBatchCopy();
            }
          )

          this.menuDivider()

          this.menuActionRow(
            KEY_BATCH_DELETE,
            `批量删除 ${this.batchCount} 项`,
            $r('sys.symbol.trash'),
            () => {
              this.onBatchDelete();
            },
            true
          )
        } else {
          this.menuActionRow(
            KEY_OPEN,
            this.isFolder ? '打开文件夹' : '打开文件',
            $r('sys.symbol.arrow_up_right'),
            () => {
              this.onOpen();
            }
          )

          if (!this.isFolder) {
            this.menuActionRow(
              KEY_PREVIEW,
              '快速预览',
              $r('sys.symbol.eye'),
              () => {
                this.onPreview();
              }
            )
          }

          this.menuDivider()

          if (!this.isFolder) {
            this.menuActionRow(
              KEY_LOCATE,
              '打开目录',
              $r('sys.symbol.folder'),
              () => {
                this.onLocate();
              }
            )
          }

          if (this.allowFileCopy) {
            this.menuActionRow(
              KEY_COPY_FILE,
              '复制',
              $r('sys.symbol.doc_text_on_doc_text'),
              () => {
                this.onCopyFile();
              }
            )
          }

          this.menuActionRow(
            KEY_COPY_PATH,
            '复制路径',
            $r('sys.symbol.link'),
            () => {
              this.onCopyPath();
            }
          )

          if (this.hasDangerGroup()) {
            this.menuDivider()

            if (!this.isFolder && this.allowShare) {
              this.menuActionRow(
                KEY_SHARE,
                '分享',
                $r('sys.symbol.share'),
                () => {
                  this.onShare();
                }
              )
            }

            if (this.allowDelete) {
              this.menuActionRow(
                KEY_DELETE,
                '删除',
                $r('sys.symbol.trash'),
                () => {
                  this.onDelete();
                },
                true
              )
            }
          }
        }
      }
      .width('100%')
    }
    .width(this.batchCount > 1 ? 152 : 128)
    .padding(AppSpace.xs + 1)
    .borderRadius(12)
    .onHover((isHover: boolean) => {
      if (!isHover && !this.triggered) {
        this.hidePill();
      }
    })
  }
}
