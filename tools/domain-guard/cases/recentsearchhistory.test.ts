import {
  decodeRecentSearches,
  encodeRecentSearches,
  pushRecentSearch,
  removeRecentSearch
} from '../.build/domain/RecentSearchHistory.ts';
import { describe, it, expect } from '../harness.ts';

describe('RecentSearchHistory / 最近搜索历史', () => {
  it('置顶去重（忽略大小写与多余空白）并按上限截断', () => {
    let list: string[] = [];
    list = pushRecentSearch(list, '  年度报告  ', 3);
    list = pushRecentSearch(list, 'Report', 3);
    list = pushRecentSearch(list, '设计稿', 3);
    list = pushRecentSearch(list, 'report', 3);
    expect(list.join('|')).assertEqual('report|设计稿|年度报告');

    list = pushRecentSearch(list, '合同', 3);
    expect(list.join('|')).assertEqual('合同|report|设计稿');
  });

  it('忽略空串，支持单项删除与 JSON 容错编解码', () => {
    const list = pushRecentSearch(['a', 'b'], '   ', 6);
    expect(list.join('|')).assertEqual('a|b');

    const removed = removeRecentSearch(list, 'A');
    expect(removed.join('|')).assertEqual('b');

    const encoded = encodeRecentSearches(['合同', 'PDF']);
    expect(decodeRecentSearches(encoded, 6).join('|')).assertEqual('合同|PDF');
    expect(decodeRecentSearches('not-json', 6).length).assertEqual(0);
  });
});
