import { FilterChip } from '../model/SearchModels';
import {
  KIND_ALL, KIND_DOCUMENT, KIND_IMAGE, KIND_VIDEO,
  KIND_AUDIO, KIND_ARCHIVE, KIND_CODE, KIND_FOLDER,
} from './SearchKinds';

export const SEARCH_FILTERS: FilterChip[] = [
  { label: '全部', mask: KIND_ALL },
  { label: '文档', mask: KIND_DOCUMENT },
  { label: '图片', mask: KIND_IMAGE },
  { label: '视频', mask: KIND_VIDEO },
  { label: '音频', mask: KIND_AUDIO },
  { label: '压缩包', mask: KIND_ARCHIVE },
  { label: '代码', mask: KIND_CODE },
  { label: '文件夹', mask: KIND_FOLDER },
];
