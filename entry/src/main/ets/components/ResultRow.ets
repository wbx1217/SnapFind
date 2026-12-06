import { common } from '@kit.AbilityKit';
import { KIND_FOLDER } from '../common/constants/SearchKinds';
import { HighlightSegment } from '../common/model/SearchModels';
import { AppColor, AppRadius, AppSize, AppSpace, AppText } from '../common/theme/AppTheme';
import { kindSymbol, kindSymbolColors } from '../common/util/FileKindIcon';
import { buildHighlightSegments } from '../common/util/HighlightUtils';
import { ResultItem } from '../data/model/ResultItem';
import { FileActionService } from '../data/service/FileActionService';

const HOVER_FADE_IN_MS: number = 80;
const HOVER_FADE_OUT_MS: number = 0;

/**
 * 单条搜索结果行：
 * - 多色语义 SymbolGlyph 图标；
 * - 单击选中并联动右侧快速预览栏，双击直接调用系统打开文件；
 * - 关键词高亮、大小/修改时间右对齐。
 */
@ComponentV2
export struct ResultRow {
  @Require @Param item: ResultItem;
  @Param selected: boolean = false;
  @Param onSelect: () => void = (): void => {};

  @Local hovered: boolean = false;
  private lastClickAt: number = 0;

  private parentDirOf(fullPath: string): string {
    const idx: number = fullPath.lastIndexOf('/');
    if (idx <= 0) {
      return fullPath;
    }
    return fullPath.slice(0, idx);
  }

  private async openNow(): Promise<void> {
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const isFolder: boolean = (this.item.hit.kind & KIND_FOLDER) !== 0;
    const ok: boolean = await FileActionService.openFile(context, this.item.path, isFolder);
    if (!ok) {
      try {
        this.getUIContext().getPromptAction().showToast({
          message: '未找到可打开此文件的应用',
          duration: 1600,
        });
      } catch (_err) {
        // ignore
      }
    }
  }

  build() {
    Column() {
      Row({ space: AppSpace.md }) {
        Stack() {
          SymbolGlyph(kindSymbol(this.item.hit.kind))
            .fontSize(19)
            .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_COLOR)
            .fontColor(kindSymbolColors(this.item.hit.kind))
        }
        .width(AppSize.iconHolder)
        .height(AppSize.iconHolder)
        .borderRadius(AppRadius.iconHolder)
        .backgroundColor(AppColor.fill)

        Column({ space: 2 }) {
          Text() {
            ForEach(buildHighlightSegments(this.item.hit.name, this.item.ranges),
              (segment: HighlightSegment, idx: number) => {
                Span(segment.text)
                  .fontColor(segment.highlight ? AppColor.textEmphasize : AppColor.textPrimary)
                  .fontWeight(segment.highlight ? FontWeight.Bold : FontWeight.Medium)
              },
              (segment: HighlightSegment, idx: number) => `${idx}_${segment.text}`)
          }
          .fontSize(AppText.body)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

          Text(this.parentDirOf(this.item.hit.path))
            .fontSize(11)
            .fontColor(AppColor.textTertiary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Column({ space: 2 }) {
          if ((this.item.hit.kind & KIND_FOLDER) === 0) {
            Text(this.item.shownSize())
              .fontSize(AppText.caption)
              .fontColor(AppColor.textSecondary)
          }
          if (this.item.failed || this.item.hit.mtime > 0 || !this.item.verified) {
            Text(this.item.shownMtime())
              .fontSize(11)
              .fontColor(AppColor.textTertiary)
          }
        }
        .alignItems(HorizontalAlign.End)
        .margin({ left: AppSpace.sm })
      }
      .width('100%')
      .height(54)
      .padding({ left: AppSpace.md, right: AppSpace.md })
      .borderRadius(10)
      .backgroundColor(
        this.selected
          ? 'rgba(10, 89, 247, 0.08)'
          : (this.hovered ? AppColor.hover : Color.Transparent)
      )
      .border({
        width: this.selected ? 0.5 : 0,
        color: this.selected ? 'rgba(10, 89, 247, 0.18)' : Color.Transparent,
      })

      if (this.item.showDivider && !this.selected) {
        Divider()
          .width('100%')
          .strokeWidth(0.5)
          .color(AppColor.divider)
          .margin({ left: 52, right: AppSpace.md })
      }
    }
    .width('100%')
    .padding({ left: 6, right: 6 })
    .onHover((isHover: boolean) => {
      this.getUIContext().animateTo({
        duration: isHover ? HOVER_FADE_IN_MS : HOVER_FADE_OUT_MS,
        curve: Curve.Sharp,
      }, () => {
        this.hovered = isHover;
      });
    })
    .onClick(() => {
      // 单击立刻选中联动预览（不与 TapGesture 竞争，零延迟）；320ms 内二次点击判定为双击打开。
      const now: number = Date.now();
      this.onSelect();
      if (now - this.lastClickAt <= 320) {
        this.lastClickAt = 0;
        this.openNow();
      } else {
        this.lastClickAt = now;
      }
    })
  }
}
