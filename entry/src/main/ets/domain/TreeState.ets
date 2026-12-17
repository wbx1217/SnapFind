import { SelectionModel } from './SelectionModel';

export const STATE_CHECKED: string = 'checked';
export const STATE_PARTIAL: string = 'partial';
export const STATE_EMPTY: string = 'empty';

/**
 * 一行目录应显示的勾选状态。
 *
 * 三条规则，**顺序不能换**：
 * 1. 名字被排除名单挡住 → 一律显示未勾选。即便历史数据里该路径同时出现在
 *    包含与名单中，也按"实际扫不到"显示，避免「打勾 + 灰字 + 已排除」三件
 *    矛盾的事挂在同一行。
 * 2. 自身在包含范围内，但子孙被排除 → 半选。父级勾选后取消某个子目录时，
 *    若父级仍显示全选，用户点完会看不出任何变化。
 * 3. 自身不在范围内，但子孙有勾选项 → 半选。
 *
 * 单独抽成纯函数是为了能测：这段逻辑独立于界面渲染，之前却只能靠人眼看。
 * `blocked` 必须由调用方用 ExcludePolicy（仅 ASCII 忽略大小写，与 Rust 对齐）计算，
 * 不要直接用原生返回的 blocked，否则非 ASCII 目录名会出现界面置灰而引擎照常扫描的分叉（P2-32）。
 */
export function rowState(model: SelectionModel, path: string, blocked: boolean): string {
  if (blocked) {
    return STATE_EMPTY;
  }
  if (model.isChecked(path)) {
    return model.hasExcludedDescendant(path) ? STATE_PARTIAL : STATE_CHECKED;
  }
  return model.isIndeterminate(path) ? STATE_PARTIAL : STATE_EMPTY;
}
