/**
 * Stale-while-revalidate 异步搜索序号门禁（纯逻辑）：
 * - 每次发出异步搜索请求递增 `latestSeq`；
 * - 收到响应时仅当 `seq === latestSeq && !cancelled` 才允许应用到列表；
 * - 过期或被取消的响应直接丢弃，保持当前列表不清空不闪烁。
 */
export class SearchSeqGate {
  private latestSeq: number = 0;

  nextSeq(): number {
    this.latestSeq += 1;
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
