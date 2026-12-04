export function formatSize(size: string): string {
  const bytes = Number(size);
  if (!isFinite(bytes) || bytes <= 0) {
    return '';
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
