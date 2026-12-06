export const LOG_DOMAIN: number = 0x4F53;
export const LOG_TAG: string = 'FileSearch';

/**
 * 一次跨语言边界最多传多少条结果。
 *
 * 实测（100 万条索引）limit 从 100 加到 10 万，query 耗时稳定在 62~77ms ——
 * 瓶颈是「扫全表判命中」，返回多少条几乎不花钱。所以这个值按**用户真的会翻到多少**定，
 * 而不是为了省时间压低。
 *
 * 200 覆盖真实使用（正常看前几十条，最多 100~200）。真要看更多，
 * 正确做法是加关键词缩小范围，而不是往下滚几千条。
 */
export const MAX_RESULTS: number = 200;

/**
 * 显示数量下拉框的选项。
 *
 * 这是**渲染规模**，不是查询上限：Rust 始终按 MAX_RESULTS 返回，
 * 这里只决定把前多少条放进列表。所以切换不需要重新查询，瞬间生效。
 */
export const DISPLAY_COUNT_OPTIONS: number[] = [20, 50, 100, 200];

/** 首次启动的默认显示数量。 */
export const DEFAULT_DISPLAY_COUNT: number = 50;

export const SEARCH_DEBOUNCE_MS: number = 120;
export const PROGRESS_POLL_MS: number = 500;
/** 「重新扫描」的最小点击间隔：连点会中断上一次扫描并让它重头遍历，纯属浪费。 */
export const RESCAN_MIN_INTERVAL_MS: number = 800;
/** 扫描中筛选条的转圈动画尺寸。 */
export const SCAN_SPINNER_SIZE: number = 16;

/**
 * 视口水合时，可见范围上下各多补多少行。
 *
 * 上下的缓冲是为了快速滚动时不出现「刚滑到的行还是旧值」的空窗。
 * 8 行约等于半屏，足够覆盖一次快速甩动。
 */
export const HYDRATE_BUFFER: number = 8;

/**
 * 单次水合的硬上限，必须与 Rust 侧 `hydrate::HYDRATE_LIMIT` 一致。
 *
 * 依据：最大化窗口实测可见 15.5 行，框架再预加载约 1 屏；
 * 按 4K 屏 / DPI 缩放取 16 行 × 2 倍预加载 × 2 倍冗余 = 64。
 * 64 × 136µs ≈ 8.7ms，在 16.7ms 帧预算内。
 */
export const HYDRATE_MAX: number = 64;
