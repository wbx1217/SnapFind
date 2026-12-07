/**
 * 扩展名 → 类型位 的查询表（与 Rust 侧 `file_kind.rs` 的表保持同步）。
 *
 * **为什么 ArkTS 侧还要一份**：Rust 的分类只在扫描时执行一次、结果随 kind 存进索引，
 * 界面拿不到「后缀 → kind」的反查能力。而「用户输了 `pdf` 但胶囊选的是『图片』」
 * 这个冲突判断必须在前端做（不能为它加一次跨语言调用）。
 *
 * 两张表必须同源：Rust 那份改动时，这里要跟着改。只影响「冲突自动切回全部」
 * 这一个行为——不同步的后果是某些后缀被判成「不认识」（视为不冲突），
 * 不会产生错误结果，只会少一次自动纠正。这个降级是可接受的。
 *
 * 用 `Map` 而不是对象字面量：避免原型链上的键（如 `constructor`）被当成扩展名命中。
 */

import {
  KIND_ARCHIVE,
  KIND_AUDIO,
  KIND_CODE,
  KIND_DOCUMENT,
  KIND_FOLDER,
  KIND_IMAGE,
  KIND_VIDEO
} from '../common/constants/SearchKinds';

function build(): Map<string, number> {
  const table: Map<string, number> = new Map<string, number>();
  const put = (exts: string[], kind: number): void => {
    for (const e of exts) {
      table.set(e, kind);
    }
  };
  put(
    ['doc', 'docx', 'pdf', 'txt', 'md', 'xls', 'xlsx', 'ppt', 'pptx', 'rtf', 'odt', 'wps', 'epub', 'mobi', 'csv', 'log'],
    KIND_DOCUMENT
  );
  put(
    ['jpg', 'jpeg', 'png', 'gif', 'bmp', 'webp', 'svg', 'heic', 'heif', 'tiff', 'ico', 'raw'],
    KIND_IMAGE
  );
  put(
    ['mp4', 'mkv', 'avi', 'mov', 'wmv', 'flv', 'webm', 'm4v', 'mpg', 'mpeg', 'rmvb'],
    KIND_VIDEO
  );
  put(
    ['mp3', 'wav', 'flac', 'aac', 'ogg', 'm4a', 'wma', 'ape', 'mid', 'midi'],
    KIND_AUDIO
  );
  put(
    ['zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz', 'iso', 'dmg', 'tgz'],
    KIND_ARCHIVE
  );
  put(
    [
      'rs', 'c', 'cc', 'cpp', 'h', 'hpp', 'java', 'js', 'ts', 'tsx', 'jsx', 'ets', 'vue', 'svelte',
      'py', 'go', 'rb', 'php', 'html', 'css', 'scss', 'json', 'xml', 'yaml', 'yml', 'toml', 'sh',
      'bat', 'ps1', 'sql', 'swift', 'kt', 'dart'
    ],
    KIND_CODE
  );
  return table;
}

const EXT_TO_KIND: Map<string, number> = build();

/** 扩展名 → 类型位；不认识返回 0。 */
export function kindOfExt(ext: string): number {
  return EXT_TO_KIND.get(ext.toLowerCase()) ?? 0;
}

/**
 * 后缀是否与给定的类型掩码相容。
 *
 * 相容的定义：`KIND_ALL`、或该后缀的 kind 落在掩码里、或后缀不认识（0）。
 * 认不出的后缀一律相容，避免系统表限制了用户的自定义扩展名。
 */
export function extMatchesMask(ext: string, typeMask: number): boolean {
  if (typeMask === KIND_FOLDER) {
    return false;
  }
  const kind: number = kindOfExt(ext);
  return kind === 0 || (kind & typeMask) !== 0;
}

/**
 * 一组后缀里**是否至少有一个**与类型掩码相容。
 *
 * 语义是「当前胶囊能不能命中至少一个后缀」：用户选「图片」又输 `pdf,jpg` 时，
 * 后缀白名单交给 Rust 取交集（图片 ∧ {pdf,jpg}），`jpg` 命中 → 有结果可看，
 * 不该判冲突。因此这里是「任一命中即相容」，而不是「有一个不属于就冲突」。
 * 唯一的空集例外：exts 为空时无后缀约束，视为相容。
 */
export function extsMatchMask(exts: string[], typeMask: number): boolean {
  if (exts.length === 0) {
    return true;
  }
  for (const ext of exts) {
    if (extMatchesMask(ext, typeMask)) {
      return true;
    }
  }
  return false;
}
