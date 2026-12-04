export const LOG_DOMAIN: number = 0x4F53;
export const LOG_TAG: string = 'FileSearch';

export const MAX_RESULTS: number = 500;
export const SEARCH_DEBOUNCE_MS: number = 120;
export const PROGRESS_POLL_MS: number = 500;
/** 「重新扫描」的最小点击间隔：扫描启动会先清空索引，连点只会让计数反复归零。 */
export const RESCAN_MIN_INTERVAL_MS: number = 800;
/** 扫描中筛选条的转圈动画尺寸。 */
export const SCAN_SPINNER_SIZE: number = 16;
