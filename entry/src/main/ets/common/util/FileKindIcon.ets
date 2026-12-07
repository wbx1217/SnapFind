import {
  KIND_ALL, KIND_ARCHIVE, KIND_AUDIO, KIND_CODE, KIND_DOCUMENT, KIND_FOLDER, KIND_IMAGE, KIND_VIDEO,
} from '../constants/SearchKinds';

/** 智能分类项定义：符号 + 语义双色（支持 HIERARCHICAL / MULTIPLE_COLOR）+ 动态推荐后缀。 */
export interface KindCategorySpec {
  readonly mask: number;
  readonly label: string;
  readonly symbol: Resource;
  readonly colors: ResourceColor[];
  readonly presetExts: string[];
}

/** 左侧智能分类完整列表：「文件夹」固定排在最后一项。 */
export const KIND_CATEGORIES: KindCategorySpec[] = [
  {
    mask: KIND_ALL,
    label: '全部文件',
    symbol: $r('sys.symbol.square_grid_2x2'),
    colors: ['#0A59F7', '#60A5FA'],
    presetExts: ['docx', 'xlsx', 'pptx', 'txt', 'pdf'],
  },
  {
    mask: KIND_DOCUMENT,
    label: '文档',
    symbol: $r('sys.symbol.doc_text'),
    colors: ['#2563EB', '#60A5FA'],
    presetExts: ['pdf', 'docx', 'xlsx', 'pptx', 'md'],
  },
  {
    mask: KIND_IMAGE,
    label: '图片',
    symbol: $r('sys.symbol.picture'),
    colors: ['#10B981', '#F59E0B'],
    presetExts: ['png', 'jpg', 'webp', 'svg'],
  },
  {
    mask: KIND_VIDEO,
    label: '视频',
    symbol: $r('sys.symbol.video'),
    colors: ['#8B5CF6', '#A78BFA'],
    presetExts: ['mp4', 'mkv', 'mov'],
  },
  {
    mask: KIND_AUDIO,
    label: '音频',
    symbol: $r('sys.symbol.music'),
    colors: ['#EC4899', '#F472B6'],
    presetExts: ['mp3', 'flac', 'wav'],
  },
  {
    mask: KIND_CODE,
    label: '代码',
    symbol: $r('sys.symbol.code'),
    colors: ['#06B6D4', '#0891B2'],
    presetExts: ['rs', 'ets', 'ts', 'json', 'py'],
  },
  {
    mask: KIND_ARCHIVE,
    label: '压缩包',
    symbol: $r('sys.symbol.archivebox'),
    colors: ['#EA580C', '#FB923C'],
    presetExts: ['zip', 'tar', '7z', 'rar'],
  },
  {
    mask: KIND_FOLDER,
    label: '文件夹',
    symbol: $r('sys.symbol.folder'),
    colors: ['#D97706', '#F59E0B'],
    presetExts: [],
  },
];

/** 按文件类型返回系统 Symbol。 */
export function kindSymbol(kind: number): Resource {
  if ((kind & KIND_FOLDER) !== 0) {
    return $r('sys.symbol.folder');
  }
  if ((kind & KIND_IMAGE) !== 0) {
    return $r('sys.symbol.picture');
  }
  if ((kind & KIND_VIDEO) !== 0) {
    return $r('sys.symbol.video');
  }
  if ((kind & KIND_AUDIO) !== 0) {
    return $r('sys.symbol.music');
  }
  if ((kind & KIND_ARCHIVE) !== 0) {
    return $r('sys.symbol.archivebox');
  }
  if ((kind & KIND_CODE) !== 0) {
    return $r('sys.symbol.code');
  }
  if ((kind & KIND_DOCUMENT) !== 0) {
    return $r('sys.symbol.doc_text');
  }
  return $r('sys.symbol.doc');
}

/** 按文件类型返回语义双色。 */
export function kindSymbolColors(kind: number): ResourceColor[] {
  if ((kind & KIND_FOLDER) !== 0) {
    return ['#D97706', '#F59E0B'];
  }
  if ((kind & KIND_IMAGE) !== 0) {
    return ['#10B981', '#F59E0B'];
  }
  if ((kind & KIND_VIDEO) !== 0) {
    return ['#8B5CF6', '#A78BFA'];
  }
  if ((kind & KIND_AUDIO) !== 0) {
    return ['#EC4899', '#F472B6'];
  }
  if ((kind & KIND_ARCHIVE) !== 0) {
    return ['#EA580C', '#FB923C'];
  }
  if ((kind & KIND_CODE) !== 0) {
    return ['#06B6D4', '#0891B2'];
  }
  if ((kind & KIND_DOCUMENT) !== 0) {
    return ['#2563EB', '#60A5FA'];
  }
  return [$r('sys.color.icon_secondary')];
}

/** 索引目录专用 Symbol：桌面/文档/下载独立图标，其余自选目录统一用文件夹图标。 */
export function scanRootSymbol(path: string): Resource {
  const leaf: string = leafName(path).toLowerCase();
  if (leaf === 'desktop') {
    return $r('sys.symbol.desktop');
  }
  if (leaf === 'documents') {
    return $r('sys.symbol.doc_text');
  }
  if (leaf === 'download' || leaf === 'downloads') {
    return $r('sys.symbol.arrow_down_circle');
  }
  return $r('sys.symbol.folder');
}

/** 索引目录专用语义双色。 */
export function scanRootColors(path: string): ResourceColor[] {
  const leaf: string = leafName(path).toLowerCase();
  if (leaf === 'desktop') {
    return ['#0284C7', '#38BDF8'];
  }
  if (leaf === 'documents') {
    return ['#2563EB', '#60A5FA'];
  }
  if (leaf === 'download' || leaf === 'downloads') {
    return ['#059669', '#34D399'];
  }
  return ['#D97706', '#F59E0B'];
}

/** 索引目录展示名称（中英文友好映射）。 */
export function scanRootLabel(path: string): string {
  const leaf: string = leafName(path);
  const low: string = leaf.toLowerCase();
  if (low === 'desktop') {
    return '桌面';
  }
  if (low === 'documents') {
    return '文档';
  }
  if (low === 'download' || low === 'downloads') {
    return '下载';
  }
  return leaf.length > 0 ? leaf : path;
}

/**
 * 侧边栏「索引目录」展示排序：
 * 1. 授权根目录直属的「桌面 → 文档 → 下载」固定置顶，建立稳定肌肉记忆；
 * 2. 其余自选目录按展示名称忽略大小写自然升序，同名时按完整路径兜底保证顺序确定。
 */
export function sortScanRoots(roots: string[], authorizedPath: string): string[] {
  const authPrefix: string = authorizedPath.replace(/\/+$/, '');
  const sorted: string[] = roots.slice();
  sorted.sort((a: string, b: string): number => {
    const rankDiff: number = pinnedRootRank(a, authPrefix) - pinnedRootRank(b, authPrefix);
    if (rankDiff !== 0) {
      return rankDiff;
    }
    const labelA: string = scanRootLabel(a);
    const labelB: string = scanRootLabel(b);
    const nameDiff: number = labelA.toLowerCase().localeCompare(labelB.toLowerCase());
    if (nameDiff !== 0) {
      return nameDiff;
    }
    return a.localeCompare(b);
  });
  return sorted;
}

function pinnedRootRank(path: string, authPrefix: string): number {
  const clean: string = path.replace(/\/+$/, '');
  if (authPrefix.length > 0) {
    const prefix: string = `${authPrefix}/`;
    if (!clean.startsWith(prefix)) {
      return 3;
    }
    const rel: string = clean.slice(prefix.length);
    if (rel.includes('/')) {
      return 3;
    }
  }
  const low: string = leafName(clean).toLowerCase();
  if (low === 'desktop') {
    return 0;
  }
  if (low === 'documents') {
    return 1;
  }
  if (low === 'download' || low === 'downloads') {
    return 2;
  }
  return 3;
}

function leafName(path: string): string {
  const idx: number = path.lastIndexOf('/');
  return idx >= 0 ? path.slice(idx + 1) : path;
}
