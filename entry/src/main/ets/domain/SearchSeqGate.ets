/**
 * 进程级全局单调递增序号分配器：
 * 主窗口（SearchViewModel）与全局快速搜索窗（QuickSearchViewModel）共享同一个 Rust 引擎的
 * `latest_search_seq` 取消水位线；若各窗口独立从 1 开始计数，后打开的窗口发出的较小 seq 会被
 * Rust 误判为过期请求而直接取消。共享全局计数器后，任意窗口的新请求 seq 永远严格递增，
 * 同时各窗口实例仍独立校验自己的 `latestSeq`。
 */
let globalSeqCounter: number = 0;

/**
 * Stale-while-revalidate 异步搜索序号门禁（纯逻辑）：
 * - 每次发出异步搜索请求从全局单调序列分配新号并记录到本实例 `latestSeq`；
 * - 收到响应时仅当 `seq === latestSeq && !cancelled` 才允许应用到列表；
 * - 过期或被取消的响应直接丢弃，保持当前列表不清空不闪烁。
 */
export class SearchSeqGate {
  private latestSeq: number = 0;

  nextSeq(): number {
    globalSeqCounter += 1;
    this.latestSeq = globalSeqCounter;
    return this.latestSeq;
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
