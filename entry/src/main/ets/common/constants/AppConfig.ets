export const LOG_DOMAIN: number = 0x4F53;
export const LOG_TAG: string = 'FileSearch';

/**
 * 一次跨语言边界最多传多少条结果。
 *
 * 这个值只决定「一次传多少」，不决定「一次建多少节点」——渲染层由 Repeat 的
 * virtualScroll 按可视区域 + 预加载区域建节点，200 条里实际存在的行组件通常只有十几行。
 * 200 覆盖真实使用（用户极少翻过 100 条），留一倍余量。
 */
export const MAX_RESULTS: number = 200;
export const SEARCH_DEBOUNCE_MS: number = 120;
export const PROGRESS_POLL_MS: number = 500;
/** 「重新扫描」的最小点击间隔：连点会中断上一次扫描并让它重头遍历，纯属浪费。 */
export const RESCAN_MIN_INTERVAL_MS: number = 800;
/** 扫描中筛选条的转圈动画尺寸。 */
export const SCAN_SPINNER_SIZE: number = 16;
