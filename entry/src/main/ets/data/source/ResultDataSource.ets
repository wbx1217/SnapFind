import { SearchHit } from 'libfilesearch.so';
import { dedupeByPath, ListOp, planListDiff } from '../../domain/ListDiff';
import { ResultItem } from '../model/ResultItem';

/**
 * 一次刷新的统计，只用于日志与排查。
 *
 * added/removed 是结构变化，updated 是内容变化（高亮区间、大小、时间）。
 * 分开记是为了排查「列表跳了」时能一眼看出是结构变了还是内容变了。
 */
export interface ApplyResult {
  added: number;
  removed: number;
  updated: number;
  total: number;
}

/**
 * 操作数超过这个值就退回整体重载。
 *
 * 逐条通知的成本是「每次都要让框架维护一次索引映射」，几百次叠加会明显卡；
 * 而操作数这么大意味着结果集几乎全换（用户刚改了关键词或筛选），
 * 这时回到顶部本来就是预期行为，整体重载不会带来额外的观感损失。
 */
const RELOAD_OP_THRESHOLD: number = 120;

/**
 * LazyForEach 的数据源。
 *
 * 只做两件事：持有结果项、把「新一次搜索结果」翻译成最小变更通知。
 * 差异计算本身在 domain/ListDiff（纯函数、可单测），这里只负责应用与通知。
 *
 * 为什么不用 onDataReloaded 一把梭：它是「重建所有子节点 + 键值比对」，
 * 每 500ms 的扫描轮询都来一次，滚动位置会被顶回顶部，用户索引期间根本没法往下看。
 */
export class ResultDataSource implements IDataSource {
  private items: ResultItem[] = [];
  private listeners: DataChangeListener[] = [];

  /**
   * 用新一次搜索的结果替换当前列表。
   *
   * 关键点：同一个 path 的 ResultItem 会被复用，不会被重新创建。
   * 这样行的节点身份稳定，框架不需要销毁重建；内容变化靠 @Trace 精确刷新。
   */
  apply(hits: SearchHit[]): ApplyResult {
    const unique: SearchHit[] = dedupeByPath(hits, (hit: SearchHit): string => hit.path);

    const byPath: Map<string, SearchHit> = new Map<string, SearchHit>();
    const nextPaths: string[] = [];
    for (let i = 0; i < unique.length; i++) {
      byPath.set(unique[i].path, unique[i]);
      nextPaths.push(unique[i].path);
    }

    const prevPaths: string[] = this.items.map((item: ResultItem): string => item.path);
    const ops: ListOp[] = planListDiff(prevPaths, nextPaths);

    let added: number = 0;
    let removed: number = 0;
    if (ops.length >= RELOAD_OP_THRESHOLD) {
      this.reload(unique, nextPaths);
      added = nextPaths.length;
      removed = prevPaths.length;
    } else {
      for (let i = 0; i < ops.length; i++) {
        const op: ListOp = ops[i];
        if (op.kind === 'delete') {
          this.items.splice(op.index, 1);
          this.emit((listener: DataChangeListener): void => {
            listener.onDataDelete(op.index);
          });
          removed++;
        } else {
          const hit: SearchHit | undefined = byPath.get(nextPaths[op.index]);
          if (hit === undefined) {
            continue;
          }
          this.items.splice(op.index, 0, new ResultItem(hit, false));
          this.emit((listener: DataChangeListener): void => {
            listener.onDataAdd(op.index);
          });
          added++;
        }
      }
    }

    // 结构稳定之后再做内容同步：顺序没变的行不会出现在 ops 里，但高亮区间可能变了。
    let updated: number = 0;
    for (let i = 0; i < this.items.length; i++) {
      const hit: SearchHit | undefined = byPath.get(this.items[i].path);
      if (hit !== undefined && this.items[i].update(hit)) {
        updated++;
      }
      // 最后一行不画分割线：这件事随「后面还有没有行」变化，只有数据源知道。
      const shouldShow: boolean = i < this.items.length - 1;
      if (this.items[i].showDivider !== shouldShow) {
        this.items[i].showDivider = shouldShow;
      }
    }

    return { added: added, removed: removed, updated: updated, total: this.items.length };
  }

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): ResultItem {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  /** 结果集几乎全换时的兜底路径：整体重建，键值不同的节点会重新走 itemGenerator。 */
  private reload(unique: SearchHit[], nextPaths: string[]): void {
    const reused: Map<string, ResultItem> = new Map<string, ResultItem>();
    for (let i = 0; i < this.items.length; i++) {
      reused.set(this.items[i].path, this.items[i]);
    }
    const next: ResultItem[] = [];
    for (let i = 0; i < nextPaths.length; i++) {
      const existing: ResultItem | undefined = reused.get(nextPaths[i]);
      next.push(existing === undefined ? new ResultItem(unique[i], false) : existing);
    }
    this.items = next;
    this.emit((listener: DataChangeListener): void => {
      listener.onDataReloaded();
    });
  }

  private emit(action: (listener: DataChangeListener) => void): void {
    for (let i = 0; i < this.listeners.length; i++) {
      action(this.listeners[i]);
    }
  }
}
