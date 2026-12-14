export type QueryFacet = 'ext' | 'type' | 'size' | 'dm' | 'kind';

export interface QueryToken {
  readonly id: string;
  readonly facet: QueryFacet;
  readonly raw: string;
  readonly label: string;
}

export interface ExtractedTokensResult {
  readonly tokens: QueryToken[];
  readonly rest: string;
}

function typeLabelFor(alias: string): string | undefined {
  switch (alias) {
    case 'folder':
    case 'folders':
    case 'dir':
    case '文件夹':
    case '目录':
      return '文件夹';
    case 'doc':
    case 'docs':
    case 'document':
    case 'documents':
    case '文档':
      return '文档';
    case 'img':
    case 'image':
    case 'images':
    case 'pic':
    case 'photo':
    case '图片':
    case '照片':
      return '图片';
    case 'video':
    case 'videos':
    case 'movie':
    case '视频':
      return '视频';
    case 'audio':
    case 'music':
    case 'sound':
    case '音频':
    case '音乐':
      return '音频';
    case 'archive':
    case 'archives':
    case 'zip':
    case '压缩包':
    case '归档':
      return '压缩包';
    case 'code':
    case 'source':
    case '代码':
      return '代码';
    default:
      return undefined;
  }
}

function sizeLabelFor(alias: string): string | undefined {
  switch (alias) {
    case 'empty':
    case '空':
      return '大小: 空文件 (0 B)';
    case 'tiny':
      return '大小: 微小 (≤16KB)';
    case 'small':
      return '大小: 较小 (16KB~1MB)';
    case 'medium':
      return '大小: 中等 (1~16MB)';
    case 'large':
      return '大小: 较大 (16~128MB)';
    case 'huge':
      return '大小: 巨大 (128MB~1GB)';
    case 'gigantic':
      return '大小: 超大 (>1GB)';
    default:
      return undefined;
  }
}

function dmLabelFor(alias: string): string | undefined {
  switch (alias) {
    case 'today':
    case '今天':
      return '时间: 今天';
    case 'yesterday':
    case '昨天':
      return '时间: 昨天';
    case 'thisweek':
    case '本周':
      return '时间: 本周';
    case 'thismonth':
    case '本月':
      return '时间: 本月';
    case 'thisyear':
    case '今年':
      return '时间: 今年';
    default:
      return undefined;
  }
}

function isValidSizeValue(v: string): boolean {
  const s = v.trim().toLowerCase();
  if (s.length === 0) {
    return false;
  }
  if (sizeLabelFor(s) !== undefined) {
    return true;
  }
  return /^(>=|<=|>|<)?(\d+(\.\d+)?(b|k|kb|m|mb|g|gb|t|tb)?)$/.test(s)
    || /^(\d+(\.\d+)?(b|k|kb|m|mb|g|gb|t|tb)?)?\.\.(\d+(\.\d+)?(b|k|kb|m|mb|g|gb|t|tb)?)?$/.test(s);
}

function isValidDmValue(v: string): boolean {
  const s = v.trim().toLowerCase();
  if (s.length === 0) {
    return false;
  }
  if (dmLabelFor(s) !== undefined) {
    return true;
  }
  if (/^\d+[hdw]$/.test(s)) {
    return true;
  }
  if (/^(>=|<=|>|<)?\d{4}(-\d{1,2}(-\d{1,2})?)?$/.test(s)) {
    return true;
  }
  return /^(\d{4}(-\d{1,2}(-\d{1,2})?)?)?\.\.(\d{4}(-\d{1,2}(-\d{1,2})?)?)?$/.test(s);
}

function formatDmLabel(val: string): string {
  const low = val.trim().toLowerCase();
  const named = dmLabelFor(low);
  if (named !== undefined) {
    return named;
  }
  const rel = /^(\d+)([hdw])$/.exec(low);
  if (rel !== null) {
    const unit = rel[2] === 'h' ? '小时' : rel[2] === 'd' ? '天' : '周';
    return `近 ${rel[1]} ${unit}`;
  }
  return `时间: ${val}`;
}

function formatSizeLabel(val: string): string {
  const low = val.trim().toLowerCase();
  const named = sizeLabelFor(low);
  if (named !== undefined) {
    return named;
  }
  const rangeIdx = low.indexOf('..');
  if (rangeIdx >= 0) {
    const lo = low.slice(0, rangeIdx).toUpperCase();
    const hi = low.slice(rangeIdx + 2).toUpperCase();
    if (lo.length > 0 && hi.length > 0) {
      return `大小: ${lo}~${hi}`;
    }
  }
  return `大小: ${val.toUpperCase()}`;
}

export function parseSingleToken(atom: string): QueryToken | null {
  if (atom.length === 0 || (atom.startsWith('"') && atom.endsWith('"'))) {
    return null;
  }
  if (atom.startsWith('*.') && atom.length > 2 && !atom.includes('/') && !atom.includes('\\')) {
    const ext = atom.slice(2).toLowerCase().replace(/\.+$/, '');
    if (ext.length === 0) {
      return null;
    }
    const raw = `ext:${ext}`;
    return { id: raw, facet: 'ext', raw, label: `后缀: ${ext}` };
  }
  const halfColon = atom.indexOf(':');
  const fullColon = atom.indexOf('：');
  let colon = -1;
  if (halfColon > 0 && fullColon > 0) {
    colon = Math.min(halfColon, fullColon);
  } else if (halfColon > 0) {
    colon = halfColon;
  } else if (fullColon > 0) {
    colon = fullColon;
  }
  if (colon <= 0) {
    return null;
  }
  const key = atom.slice(0, colon).toLowerCase();
  const val = atom.slice(colon + 1);
  if (key === 'ext' && val.length > 0) {
    const list = val
      .split(/[;,|；，]/)
      .map((s) => s.trim().toLowerCase().replace(/^[*\.]+|\.+$/g, ''))
      .filter((s) => s.length > 0);
    if (list.length === 0) {
      return null;
    }
    const raw = `ext:${list.join(';')}`;
    return { id: raw, facet: 'ext', raw, label: `后缀: ${list.join(', ')}` };
  }
  if (key === 'type' && val.length > 0) {
    const parts = val.split(/[;,|；，]/).map((s) => s.trim().toLowerCase()).filter((s) => s.length > 0);
    const labels: string[] = [];
    for (const p of parts) {
      const lbl = typeLabelFor(p);
      if (lbl === undefined) {
        return null;
      }
      labels.push(lbl);
    }
    if (labels.length === 0) {
      return null;
    }
    const raw = `type:${parts.join(';')}`;
    return { id: raw, facet: 'type', raw, label: `类型: ${labels.join(', ')}` };
  }
  if (key === 'size' && isValidSizeValue(val)) {
    const normVal = val.trim().toLowerCase();
    const raw = `size:${normVal}`;
    return { id: raw, facet: 'size', raw, label: formatSizeLabel(normVal) };
  }
  if (key === 'dm' && isValidDmValue(val)) {
    const normVal = val.trim().toLowerCase();
    const raw = `dm:${normVal}`;
    return { id: raw, facet: 'dm', raw, label: formatDmLabel(normVal) };
  }
  if ((key === 'file' || key === 'folder') && val.length === 0) {
    const raw = `${key}:`;
    return { id: raw, facet: 'kind', raw, label: key === 'file' ? '仅文件' : '仅文件夹' };
  }
  return null;
}

function splitAtoms(text: string): string[] {
  const atoms: string[] = [];
  let cur = '';
  let inQuotes = false;
  for (let i = 0; i < text.length; i++) {
    const ch = text[i];
    if (ch === '"') {
      inQuotes = !inQuotes;
      cur += ch;
    } else if (!inQuotes && /\s/.test(ch)) {
      if (cur.length > 0) {
        atoms.push(cur);
        cur = '';
      }
    } else {
      cur += ch;
    }
  }
  if (cur.length > 0) {
    atoms.push(cur);
  }
  return atoms;
}

/**
 * 仅在非 IME 组合态且词元后已出现空格（无论是文末还是文首/文中插入）时提取已完成条件为 Token，
 * 正在输入中且后面尚未敲空格的末尾词元留在输入框内。
 */
export function extractCompletedTokens(text: string, isComposing: boolean): ExtractedTokensResult {
  if (isComposing || text.length === 0 || !/\s/.test(text)) {
    return { tokens: [], rest: text };
  }
  const trailingSpace = /\s$/.test(text);
  const atoms = splitAtoms(text);
  const completedCount = trailingSpace ? atoms.length : Math.max(0, atoms.length - 1);
  if (completedCount === 0) {
    return { tokens: [], rest: text };
  }

  const tokens: QueryToken[] = [];
  const restParts: string[] = [];
  for (let i = 0; i < atoms.length; i++) {
    const atom = atoms[i];
    if (i < completedCount) {
      const parsed = parseSingleToken(atom);
      if (parsed !== null) {
        if (!tokens.some((t) => t.id === parsed.id)) {
          tokens.push(parsed);
        }
        continue;
      }
    }
    restParts.push(atom);
  }
  if (tokens.length === 0) {
    return { tokens: [], rest: text };
  }
  const joined = restParts.join(' ');
  const rest = joined.length > 0 && trailingSpace ? `${joined} ` : joined;
  return { tokens, rest };
}

/** 合并同 facet 的唯一替换（如 size / dm / kind 单选替换，或 ext 追加）。 */
export function upsertFacetToken(existing: QueryToken[], next: QueryToken | null, replaceFacet: QueryFacet): QueryToken[] {
  const filtered = existing.filter((t) => t.facet !== replaceFacet);
  if (next === null) {
    return filtered;
  }
  return [...filtered, next];
}

export function composeFullQuery(tokens: QueryToken[], typedText: string): string {
  const parts: string[] = tokens.map((t) => t.raw);
  const trimmed = typedText.trim();
  if (trimmed.length > 0) {
    parts.push(trimmed);
  }
  return parts.join(' ');
}

/** 计算给定可用宽度下是否需要将多枚 Token 折叠为单个计数胶囊（保证输入框至少保留 reserveInputWidth）。 */
export function shouldCollapseTokens(
  tokens: QueryToken[],
  containerWidth: number,
  reserveInputWidth: number = 120
): boolean {
  if (tokens.length <= 1) {
    return false;
  }
  let estWidth = 0;
  for (const t of tokens) {
    // 估算胶囊宽度：左右内边距 + 文本宽度 + 关闭按钮
    estWidth += 28 + t.label.length * 10 + 6;
  }
  return estWidth + reserveInputWidth > containerWidth;
}

/** 检测输入串中是否包含 `'exact` 严格字面匹配前缀（支持任意位置词元）。 */
export function hasStrictLiteralToken(text: string): boolean {
  const atoms = splitAtoms(text);
  for (const atom of atoms) {
    if (atom.startsWith("'") && atom.length > 1) {
      return true;
    }
  }
  return false;
}

/** 检测输入串中是否存在至少一个非语法条件的文件名搜索词。 */
export function hasPlainNameTerm(text: string): boolean {
  const atoms = splitAtoms(text);
  for (const atom of atoms) {
    if (parseSingleToken(atom) === null) {
      return true;
    }
  }
  return false;
}

/**
 * 判断按下 Backspace 时是否应当弹出最后一枚内联 Token：
 * - 输入文本为空且存在 Token；或
 * - 光标位于索引 0 且无选区且存在 Token。
 */
export function shouldPopTokenOnBackspace(
  query: string,
  cursorStart: number,
  cursorEnd: number,
  tokenCount: number
): boolean {
  if (tokenCount <= 0) {
    return false;
  }
  if (query.length === 0) {
    return true;
  }
  return cursorStart === 0 && cursorEnd === 0;
}
