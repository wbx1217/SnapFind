export const MAX_RECENT_SEARCHES: number = 6;
const MAX_TERM_LENGTH: number = 64;

/**
 * 轻量最近搜索历史纯逻辑模块（零平台依赖）：
 * - 仅保存用户明确提交（回车或点击结果）的有效词；
 * - 大小写不敏感去重并置顶，上限 6 条，保持搜索栏零负担。
 */
export function normalizeRecentTerm(raw: string): string {
  const trimmed: string = raw.trim().replace(/\s+/g, ' ');
  if (trimmed.length === 0) {
    return '';
  }
  return trimmed.length > MAX_TERM_LENGTH ? trimmed.slice(0, MAX_TERM_LENGTH) : trimmed;
}

export function pushRecentSearch(
  history: string[],
  raw: string,
  maxItems: number = MAX_RECENT_SEARCHES
): string[] {
  const term: string = normalizeRecentTerm(raw);
  if (term.length === 0 || maxItems <= 0) {
    return history.slice();
  }
  const key: string = term.toLowerCase();
  const next: string[] = [term];
  for (let i = 0; i < history.length && next.length < maxItems; i++) {
    const item: string = normalizeRecentTerm(history[i]);
    if (item.length > 0 && item.toLowerCase() !== key) {
      next.push(item);
    }
  }
  return next;
}

export function removeRecentSearch(history: string[], term: string): string[] {
  const key: string = normalizeRecentTerm(term).toLowerCase();
  if (key.length === 0) {
    return history.slice();
  }
  return history.filter((item: string): boolean => normalizeRecentTerm(item).toLowerCase() !== key);
}

export function encodeRecentSearches(history: string[]): string {
  return JSON.stringify(history);
}

export function decodeRecentSearches(raw: string, maxItems: number = MAX_RECENT_SEARCHES): string[] {
  if (raw.length === 0 || maxItems <= 0) {
    return [];
  }
  try {
    const parsed: Object = JSON.parse(raw) as Object;
    if (!Array.isArray(parsed)) {
      return [];
    }
    const result: string[] = [];
    const seen: Set<string> = new Set<string>();
    const arr: Object[] = parsed as Object[];
    for (let i = 0; i < arr.length && result.length < maxItems; i++) {
      if (typeof arr[i] !== 'string') {
        continue;
      }
      const term: string = normalizeRecentTerm(arr[i] as string);
      const key: string = term.toLowerCase();
      if (term.length > 0 && !seen.has(key)) {
        seen.add(key);
        result.push(term);
      }
    }
    return result;
  } catch (_err) {
    return [];
  }
}
