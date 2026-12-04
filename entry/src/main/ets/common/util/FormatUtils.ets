export function formatSize(size: string): string {
  // 空串是「字段没给」，不是 0 字节：Number('') === 0 会把缺数据画成「0 B」。
  if (size.length === 0) {
    return '';
  }
  const bytes = Number(size);
  if (!isFinite(bytes) || bytes < 0) {
    return '';
  }
  // 0 字节是真信息（空文件/占位文件），不是「没数据」，要显式写出来。
  if (bytes === 0) {
    return '0 B';
  }
  if (bytes < 1024) {
    return `${bytes} B`;
  }
  if (bytes < 1024 * 1024) {
    return `${(bytes / 1024).toFixed(1)} KB`;
  }
  if (bytes < 1024 * 1024 * 1024) {
    return `${(bytes / 1024 / 1024).toFixed(1)} MB`;
  }
  return `${(bytes / 1024 / 1024 / 1024).toFixed(2)} GB`;
}

/**
 * 修改时间：按「距今多远」换粒度，不做全量日期。
 *
 * - 今天 → `14:32`（这时用户关心的是几小时内改的）
 * - 今年 → `8月12日`（省掉年份，降低噪声）
 * - 更早 → `2025/08/12`（跨年必须带年，否则会误读）
 *
 * mtime 是 Unix 秒（Rust 侧 `modified().duration_since(UNIX_EPOCH).as_secs()`），
 * 不是毫秒；传 0 表示元数据取不到，返回空串而不是 1970 年。
 */
export function formatMtime(seconds: number): string {
  if (!isFinite(seconds) || seconds <= 0) {
    return '';
  }
  const d: Date = new Date(seconds * 1000);
  if (isNaN(d.getTime())) {
    // 单位传错（给成毫秒）会得到 Invalid Date，此时宁可空着也不要画出 NaN。
    return '';
  }
  const now: Date = new Date();
  const pad = (n: number): string => n < 10 ? `0${n}` : `${n}`;
  const sameDay: boolean = d.getFullYear() === now.getFullYear()
    && d.getMonth() === now.getMonth()
    && d.getDate() === now.getDate();
  if (sameDay) {
    return `${pad(d.getHours())}:${pad(d.getMinutes())}`;
  }
  if (d.getFullYear() === now.getFullYear()) {
    return `${d.getMonth() + 1}月${d.getDate()}日`;
  }
  return `${d.getFullYear()}/${pad(d.getMonth() + 1)}/${pad(d.getDate())}`;
}

/**
 * 耗时展示：性能数字要能一眼读懂量级，不要一律「1234 ms」。
 *
 * - 亚毫秒显示「<1 ms」，避免出现「0 ms」这种看起来像没执行的结果；
 * - 1 秒以上换成秒，秒以上换成分钟，位数固定住，读数不会跳动。
 */
export function formatDuration(ms: number): string {
  if (!isFinite(ms) || ms < 0) {
    return '—';
  }
  if (ms < 1) {
    return '<1 ms';
  }
  if (ms < 1000) {
    return `${Math.round(ms)} ms`;
  }
  const seconds: number = ms / 1000;
  if (seconds < 10) {
    return `${seconds.toFixed(1)} s`;
  }
  if (seconds < 60) {
    return `${Math.round(seconds)} s`;
  }
  return `${(seconds / 60).toFixed(1)} min`;
}
