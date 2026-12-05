import { MatchRange, SearchHit } from 'libfilesearch.so';
import { sameRanges } from '../../common/util/HighlightUtils';
import { formatMtime, formatSize } from '../../common/util/FormatUtils';

/**
 * 列表里的一条结果，也是它的「身份」。
 *
 * 为什么放在 data/model 而不是 viewmodel：
 * 它由数据源（data/source）创建和维护，viewmodel 与 components 只读。
 * 放在 viewmodel 会让 data → viewmodel 反向依赖；放在这里，依赖方向仍是
 * components → viewmodel → data。@Trace 只是它作为「行状态对象」的属性，
 * 不改变它属于数据模型这件事。
 *
 * 为什么不让 ResultRow 直接拿 SearchHit：
 * LazyForEach 只认键值，键值不变就不会重跑 itemGenerator（官方使用限制原文：
 * 「LazyForEach 依赖生成的键值判断是否刷新子组件，键值不变则不触发刷新」）。
 * 之前为了刷高亮，把 query / activeMask 拼进键值，代价是换一次筛选整表重建、
 * 滚动位置丢失。改成「键值 = path，内容变化由 @Trace 驱动」之后：
 * 键值只表达「这是哪一行」，内容变化（高亮区间、分割线）由状态管理 V2 精确刷新，
 * 官方对 @ObservedV2 + @Trace 的定义就是「属性变化触发绑定该属性的 UI 组件刷新」。
 *
 * 字段取舍：
 * - path 只读，作为身份，永不变化；
 * - hit / ranges 分开放：同一 path 下 name/size/mtime 基本不变，ranges 每次查询都变，
 *   分开才能做到「只改真的变了的那个」；
 * - showDivider 由数据源维护：最后一行不画线这件事依赖「我在不在末尾」，
 *   而末尾这件事只有数据源知道；写在行内靠 index 判断，行一旦不重建就会留一条旧线。
 */
@ObservedV2
export class ResultItem {
  readonly path: string;
  @Trace hit: SearchHit;
  @Trace ranges: MatchRange[];
  @Trace showDivider: boolean;

  constructor(hit: SearchHit, showDivider: boolean) {
    this.path = hit.path;
    this.hit = hit;
    this.ranges = hit.ranges;
    this.showDivider = showDivider;
  }

  /**
   * 用新一次搜索的结果更新自己，返回是否真的有变化。
   *
   * 返回值的意义在于「不要无谓地写 @Trace 字段」：扫描期间每 500ms 重搜一次，
   * 大部分行的区间根本没变，无脑赋值会让整屏可见行每次都重绘。
   */
  update(hit: SearchHit): boolean {
    const metaSame: boolean = this.hit.name === hit.name
      && this.hit.kind === hit.kind
      && this.hit.size === hit.size
      && this.hit.mtime === hit.mtime;
    if (metaSame && sameRanges(this.ranges, hit.ranges)) {
      // 值没变但确认状态可能变了（从「旧值」变成「已校准」），也要写回：
      // 否则行上的弱化显示（若有）不会消失。
      if (this.hit.verified !== hit.verified) {
        this.hit = hit;
        return true;
      }
      return false;
    }
    this.hit = hit;
    this.ranges = hit.ranges;
    return true;
  }

  /**
   * 视口水合回填：只替换 size/mtime（以及 verified 标记），不动高亮与身份。
   *
   * 单独一个方法而不是走 `update`，是因为水合只拿到元数据、拿不到 ranges，
   * 用 `update` 会把高亮区间冲掉。
   */
  updateMeta(size: string, mtime: number): void {
    if (this.hit.size === size && this.hit.mtime === mtime && this.hit.verified) {
      return;
    }
    // SearchHit 是 interface，直接改字段即可；@Trace 在 hit 上，整块替换更稳妥。
    const next: SearchHit = {
      name: this.hit.name,
      path: this.hit.path,
      kind: this.hit.kind,
      size: size,
      mtime: mtime,
      verified: true,
      ranges: this.hit.ranges
    };
    this.hit = next;
  }

  /** 本条的 size/mtime 是否已是本轮扫描确认过的真值。 */
  get verified(): boolean {
    return this.hit.verified;
  }

  /**
   * 展示用的大小文本。
   *
   * 未确认且值为 0 时给占位符 `--`，而不是「0 B」：
   * 扫描期新发现的条目 `MetaCell` 初值是 0/0，直接格式化会显示成「0 B」，
   * 和真的空文件无法区分 —— 那是可见的错误数据。
   * 一旦本轮 stat 回来（视口水合或后台扫描），verified 变 true，这里立刻显示真值。
   */
  shownSize(): string {
    if (!this.hit.verified && this.hit.size === '0') {
      return '--';
    }
    return formatSize(this.hit.size);
  }

  /**
   * 展示用的修改时间文本。
   *
   * 同 shownSize：未确认的 0 不画成 1970-01-01，给占位符。
   */
  shownMtime(): string {
    if (!this.hit.verified && this.hit.mtime <= 0) {
      return '--';
    }
    return formatMtime(this.hit.mtime);
  }
}
