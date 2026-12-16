import { AppColor, AppSpace } from '../common/theme/AppTheme';

const KEY_OPEN: string = 'open';
const KEY_PREVIEW: string = 'preview';
const KEY_LOCATE: string = 'locate';
const KEY_COPY_FILE: string = 'copy_file';
const KEY_COPY_PATH: string = 'copy_path';
const KEY_SHARE: string = 'share';
const KEY_DELETE: string = 'delete';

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
  @Event onOpen: () => void = (): void => {};
  @Event onPreview: () => void = (): void => {};
  @Event onLocate: () => void = (): void => {};
  @Event onCopyFile: () => void = (): void => {};
  @Event onCopyPath: () => void = (): void => {};
  @Event onShare: () => void = (): void => {};
  @Event onDelete: () => void = (): void => {};

  @Local hoveredKey: string = '';
  @Local pillY: number = 0;
  @Local pillVisible: boolean = false;

  private triggered: boolean = false;

  /** 根据菜单项布局精确计算各选项的纵向坐标，避免运行时测量抖动。 */
  private offsetYOf(key: string): number {
    const step: number = ITEM_HEIGHT + ITEM_GAP;
    const afterDivider: number = DIVIDER_BLOCK_HEIGHT + ITEM_GAP;
    if (this.isFolder) {
      if (key === KEY_OPEN) {
        return 0;
      }
      if (key === KEY_COPY_FILE) {
        return step + afterDivider;
      }
      if (key === KEY_COPY_PATH) {
        return step * 2 + afterDivider;
      }
      return step * 3 + afterDivider * 2;
    }
    if (key === KEY_OPEN) {
      return 0;
    }
    if (key === KEY_PREVIEW) {
      return step;
    }
    if (key === KEY_LOCATE) {
      return step * 2 + afterDivider;
    }
    if (key === KEY_COPY_FILE) {
      return step * 3 + afterDivider;
    }
    if (key === KEY_COPY_PATH) {
      return step * 4 + afterDivider;
    }
    if (key === KEY_SHARE) {
      return step * 5 + afterDivider * 2;
    }
    return step * 6 + afterDivider * 2;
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
          color: 'rgba(15, 23, 42, 0.05)',
          offsetY: 1,
        })
        .opacity(this.pillVisible ? 1 : 0)
        .translate({ y: this.pillY })
        .hitTestBehavior(HitTestMode.None)

      Column({ space: ITEM_GAP }) {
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

        this.menuActionRow(
          KEY_COPY_FILE,
          '复制',
          $r('sys.symbol.doc_text_on_doc_text'),
          () => {
            this.onCopyFile();
          }
        )

        this.menuActionRow(
          KEY_COPY_PATH,
          '复制路径',
          $r('sys.symbol.link'),
          () => {
            this.onCopyPath();
          }
        )

        this.menuDivider()

        if (!this.isFolder) {
          this.menuActionRow(
            KEY_SHARE,
            '分享',
            $r('sys.symbol.share'),
            () => {
              this.onShare();
            }
          )
        }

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
      .width('100%')
    }
    .width(128)
    .padding(AppSpace.xs + 1)
    .borderRadius(12)
    .onHover((isHover: boolean) => {
      if (!isHover && !this.triggered) {
        this.hidePill();
      }
    })
  }
}
