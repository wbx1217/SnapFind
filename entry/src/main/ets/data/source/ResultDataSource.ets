import { SearchHit } from 'libfilesearch.so';

/** LazyForEach 所需的虚拟列表数据源，只负责数据容器与变更通知。 */
export class ResultDataSource implements IDataSource {
  private hits: SearchHit[] = [];
  private listeners: DataChangeListener[] = [];

  setData(hits: SearchHit[]): void {
    this.hits = hits;
    this.listeners.forEach((listener: DataChangeListener) => {
      listener.onDataReloaded();
    });
  }

  totalCount(): number {
    return this.hits.length;
  }

  getData(index: number): SearchHit {
    return this.hits[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }
}
