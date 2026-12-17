/**
 * 进程级全局单调递增序号分配器：
 * 主窗口（SearchViewModel）与全局快速搜索窗（QuickSearchViewModel）共享同一个 Rust 引擎的
 * 取消水位线基准；若各窗口独立从 1 开始计数，跨窗口请求会出现序号比较混乱。
 * 共享全局计数器后，任意窗口的新请求 seq 永远严格递增，同时各窗口实例仍独立校验自己的
 * `latestSeq`。跨窗口取消由原生按 lane（主窗 0 / 快搜 1）隔离（P2-02）。
 */
let globalSeqCounter: number = 0;

/**
 * Stale-while-revalidate 异步搜索序号门禁（纯逻辑）：
 * - 每次发出异步搜索请求从全局单调序列分配新号并记录到本实例 `latestSeq`；
 * - 收到响应时仅当 `seq === latestSeq && !cancelled` 才允许应用到列表；
 * - 过期或被取消的响应直接丢弃，保持当前列表不清空不闪烁；
 * - 本地失效操作（清空结果、删除条目、空范围、用户发起新查询）调用 `invalidate()`：
 *   推进 `latestSeq` 但不发请求，让所有在途响应立即过期，无法回填已清除/已删除的数据（P2-03）。
 */
export class SearchSeqGate {
  private latestSeq: number = 0;

  nextSeq(): number {
    globalSeqCounter += 1;
    this.latestSeq = globalSeqCounter;
    return this.latestSeq;
  }

  /**
   * 推进门禁但不发请求：任何已发出、尚未返回的响应 seq 都小于新的 `latestSeq`，
   * 因此 `shouldApply` 一律返回 false。返回新的门禁值供调用方记录/诊断。
   */
  invalidate(): number {
    return this.nextSeq();
  }

  currentSeq(): number {
    return this.latestSeq;
  }

  shouldApply(responseSeq: number, cancelled: boolean): boolean {
    if (cancelled) {
      return false;
    }
    return responseSeq === this.latestSeq;
  }
}
