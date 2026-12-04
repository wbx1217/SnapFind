import {
  KIND_ARCHIVE, KIND_AUDIO, KIND_CODE, KIND_DOCUMENT, KIND_FOLDER, KIND_IMAGE, KIND_VIDEO,
} from '../constants/SearchKinds';

/**
 * 文件类型 → 系统符号。
 *
 * 只用 sys.symbol 预置符号：随系统主题着色、深浅色自动适配、矢量不糊，
 * 也不用为每种类型各准备一套位图。这是 HDS 对「列表前置图标」的推荐做法
 * （前图标只表达类别，不用彩色，颜色统一走 icon_secondary）。
 */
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
    return $r('sys.symbol.doc');
  }
  return $r('sys.symbol.doc');
}
