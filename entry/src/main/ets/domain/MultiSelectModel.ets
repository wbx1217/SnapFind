/**
 * 列表多选状态模型（纯逻辑，零平台依赖）：
 * - 普通单击：单选该行并设为 Shift 锚点；
 * - Ctrl + 点击：切换该行选中状态（保底至少保留 1 项或允许减到剩余项）；
 * - Shift + 点击：选中锚点到目标行之间的连续闭区间；
 * - 列表变更后自动剔除已不存在的幽灵路径。
 */
export interface MultiSelectState {
  readonly paths: string[];
  readonly anchorPath: string;
}

export function emptyMultiSelect(): MultiSelectState {
  return { paths: [], anchorPath: '' };
}

export function selectSinglePath(path: string): MultiSelectState {
  if (path.length === 0) {
    return emptyMultiSelect();
  }
  return { paths: [path], anchorPath: path };
}

export function toggleMultiSelectPath(state: MultiSelectState, path: string): MultiSelectState {
  if (path.length === 0) {
    return state;
  }
  const idx: number = state.paths.indexOf(path);
  if (idx >= 0) {
    // 仅剩最后一项时保持选中，避免详情栏无端变空
    if (state.paths.length <= 1) {
      return state;
    }
    const next: string[] = state.paths.slice();
    next.splice(idx, 1);
    const nextAnchor: string = state.anchorPath === path ? next[next.length - 1] : state.anchorPath;
    return { paths: next, anchorPath: nextAnchor };
  }
  const next: string[] = state.paths.slice();
  next.push(path);
  return { paths: next, anchorPath: path };
}

export function selectMultiRange(
  state: MultiSelectState,
  orderedPaths: string[],
  targetPath: string
): MultiSelectState {
  const targetIdx: number = orderedPaths.indexOf(targetPath);
  if (targetIdx < 0) {
    return selectSinglePath(targetPath);
  }
  const anchor: string = state.anchorPath.length > 0 ? state.anchorPath : (state.paths[0] ?? targetPath);
  const anchorIdx: number = orderedPaths.indexOf(anchor);
  if (anchorIdx < 0) {
    return selectSinglePath(targetPath);
  }
  const from: number = Math.min(anchorIdx, targetIdx);
  const to: number = Math.max(anchorIdx, targetIdx);
  const next: string[] = orderedPaths.slice(from, to + 1);
  return { paths: next, anchorPath: anchor };
}

export function reconcileMultiSelect(
  state: MultiSelectState,
  visiblePaths: string[],
  fallbackPrimaryPath: string
): MultiSelectState {
  if (visiblePaths.length === 0) {
    return emptyMultiSelect();
  }
  const visibleSet: Set<string> = new Set<string>(visiblePaths);
  const kept: string[] = state.paths.filter((p: string): boolean => visibleSet.has(p));
  if (kept.length === 0) {
    return fallbackPrimaryPath.length > 0 && visibleSet.has(fallbackPrimaryPath)
      ? selectSinglePath(fallbackPrimaryPath)
      : selectSinglePath(visiblePaths[0]);
  }
  const anchor: string = visibleSet.has(state.anchorPath) ? state.anchorPath : kept[kept.length - 1];
  return { paths: kept, anchorPath: anchor };
}
