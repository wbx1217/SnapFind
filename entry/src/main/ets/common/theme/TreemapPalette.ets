import {
  KIND_ARCHIVE, KIND_AUDIO, KIND_CODE, KIND_DOCUMENT, KIND_FOLDER, KIND_IMAGE, KIND_OTHER, KIND_VIDEO,
} from '../constants/SearchKinds';

/**
 * Treemap Canvas 专用色板（主题层）。
 *
 * 六个主色与 common/util/FileKindIcon.ets 的语义双色严格一致，Canvas 不能用 ResourceColor，
 * 因此在这里提供纯字符串版本。三段色阶直接采用视觉原型 CATEGORIES 里精调的清透亚克力色，
 * 不再用主色线性混白/混黑——后者会发灰发脏，失去玻璃垫层的通透感。
 */

interface AcrylicTones {
  lightHi: string;
  lightMid: string;
  lightLo: string;
  darkHi: string;
  darkMid: string;
  darkLo: string;
}

/** 与原型 snapfind_treemap_prototype.html 的 CATEGORIES 逐值对齐。 */
const DOCUMENT_TONES: AcrylicTones = {
  lightHi: '#F5F9FF', lightMid: '#E3EEFF', lightLo: '#CFE1FE',
  darkHi: '#24385C', darkMid: '#1C2C49', darkLo: '#142038',
};
const IMAGE_TONES: AcrylicTones = {
  lightHi: '#F2FDF8', lightMid: '#DCFCEB', lightLo: '#C2F5DC',
  darkHi: '#1B4236', darkMid: '#15342A', darkLo: '#0F261F',
};
const VIDEO_TONES: AcrylicTones = {
  lightHi: '#F8F5FF', lightMid: '#ECE4FF', lightLo: '#DDD0FE',
  darkHi: '#372959', darkMid: '#2B2047', darkLo: '#201836',
};
const AUDIO_TONES: AcrylicTones = {
  lightHi: '#FFF5FA', lightMid: '#FDE4F1', lightLo: '#FBCFE6',
  darkHi: '#4D223B', darkMid: '#3D1A2E', darkLo: '#2E1322',
};
const CODE_TONES: AcrylicTones = {
  lightHi: '#F2FEFF', lightMid: '#DAF8FC', lightLo: '#BFF1F8',
  darkHi: '#18404D', darkMid: '#12323D', darkLo: '#0D252E',
};
const ARCHIVE_TONES: AcrylicTones = {
  lightHi: '#FFF8F2', lightMid: '#FFEBD9', lightLo: '#FFD8B8',
  darkHi: '#4D2C18', darkMid: '#3D2212', darkLo: '#2E190D',
};
const OTHER_TONES: AcrylicTones = {
  lightHi: '#F7F9FC', lightMid: '#EAEFF6', lightLo: '#DCE3EE',
  darkHi: '#2A3140', darkMid: '#222835', darkLo: '#1A1F29',
};
/** 目录本体不画叶子渐变；此色阶只用于语义色点与构成条兜底。 */
const FOLDER_TONES: AcrylicTones = {
  lightHi: '#FFFBF2', lightMid: '#FDF0DC', lightLo: '#F9E1B8',
  darkHi: '#493719', darkMid: '#392B13', darkLo: '#291F0E',
};

function hexToRgb(hex: string): number[] {
  const raw: string = hex.startsWith('#') ? hex.substring(1) : hex;
  if (raw.length !== 6) {
    return [100, 116, 139];
  }
  return [
    parseInt(raw.substring(0, 2), 16),
    parseInt(raw.substring(2, 4), 16),
    parseInt(raw.substring(4, 6), 16),
  ];
}

export class TreemapPalette {
  static readonly document: string = '#2563EB';
  static readonly image: string = '#10B981';
  static readonly video: string = '#8B5CF6';
  static readonly audio: string = '#EC4899';
  static readonly code: string = '#06B6D4';
  static readonly archive: string = '#EA580C';
  static readonly folder: string = '#D97706';
  static readonly other: string = '#64748B';
  /** 选中描边：与文档语义主色一致。 */
  static readonly accent: string = '#2563EB';
  /** 瓦片上的文字色，深浅两套。 */
  static readonly textOnTileDark: string = '#E2E8F0';
  static readonly textOnTileLight: string = '#0F172A';

  /** 画布底板的环境微光色（深色 / 浅色）。 */
  static readonly canvasDark: string = '#0F172A';
  static readonly canvasLight: string = '#EFF4FB';
  static readonly glowCool: string = '#60A5FA';
  static readonly glowWarm: string = '#F0ABFC';

  static base(kind: number): string {
    if ((kind & KIND_FOLDER) !== 0) {
      return TreemapPalette.folder;
    }
    if ((kind & KIND_DOCUMENT) !== 0) {
      return TreemapPalette.document;
    }
    if ((kind & KIND_IMAGE) !== 0) {
      return TreemapPalette.image;
    }
    if ((kind & KIND_VIDEO) !== 0) {
      return TreemapPalette.video;
    }
    if ((kind & KIND_AUDIO) !== 0) {
      return TreemapPalette.audio;
    }
    if ((kind & KIND_CODE) !== 0) {
      return TreemapPalette.code;
    }
    if ((kind & KIND_ARCHIVE) !== 0) {
      return TreemapPalette.archive;
    }
    if ((kind & KIND_OTHER) !== 0) {
      return TreemapPalette.other;
    }
    return TreemapPalette.other;
  }

  private static tones(kind: number): AcrylicTones {
    if ((kind & KIND_DOCUMENT) !== 0) {
      return DOCUMENT_TONES;
    }
    if ((kind & KIND_IMAGE) !== 0) {
      return IMAGE_TONES;
    }
    if ((kind & KIND_VIDEO) !== 0) {
      return VIDEO_TONES;
    }
    if ((kind & KIND_AUDIO) !== 0) {
      return AUDIO_TONES;
    }
    if ((kind & KIND_CODE) !== 0) {
      return CODE_TONES;
    }
    if ((kind & KIND_ARCHIVE) !== 0) {
      return ARCHIVE_TONES;
    }
    if ((kind & KIND_FOLDER) !== 0) {
      return FOLDER_TONES;
    }
    return OTHER_TONES;
  }

  /** 叶子瓦片的三段斜向亚克力渐变：亮端 → 中间 → 暗端。 */
  static steps(kind: number, isDark: boolean): string[] {
    const tones: AcrylicTones = TreemapPalette.tones(kind);
    return isDark
      ? [tones.darkHi, tones.darkMid, tones.darkLo]
      : [tones.lightHi, tones.lightMid, tones.lightLo];
  }

  static rgba(hex: string, alpha: number): string {
    const rgb: number[] = hexToRgb(hex);
    const a: number = Math.max(0, Math.min(1, alpha));
    return `rgba(${rgb[0]}, ${rgb[1]}, ${rgb[2]}, ${a})`;
  }

  static label(kind: number): string {
    if ((kind & KIND_FOLDER) !== 0) {
      return '文件夹';
    }
    if ((kind & KIND_DOCUMENT) !== 0) {
      return '文档';
    }
    if ((kind & KIND_IMAGE) !== 0) {
      return '图片';
    }
    if ((kind & KIND_VIDEO) !== 0) {
      return '视频';
    }
    if ((kind & KIND_AUDIO) !== 0) {
      return '音频';
    }
    if ((kind & KIND_CODE) !== 0) {
      return '代码';
    }
    if ((kind & KIND_ARCHIVE) !== 0) {
      return '压缩包';
    }
    return '其他';
  }
}
