export const LOG_DOMAIN: number = 0x4F53;
export const LOG_TAG: string = 'FileSearch';

/**
 * 一次跨语言边界最多传多少条结果。
 *
 * 这个值只决定「一次传多少」，不决定「一次建多少节点」——渲染层由 Repeat 的
 * virtualScroll 按可视区域 + 预加载区域建节点，300 条里实际存在的行组件通常只有十几行。
 *
 * 300 覆盖真实使用（正常用户看前几十条，最多 100~300 条）。
 * 实测 limit 从 200 加到 1000，查询耗时几乎不变（6.1ms vs 6.1ms）——
 * 瓶颈是「扫全表判命中」，返回多少条几乎不花钱。所以不为了省时间压低它，
 * 而是按「用户真的会翻到多少」定。
 */
export const MAX_RESULTS: number = 300;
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

/** 扫描完成后「已是最新」提示停留多久再收起。 */
export const UPDATED_HOLD_MS: number = 2400;
