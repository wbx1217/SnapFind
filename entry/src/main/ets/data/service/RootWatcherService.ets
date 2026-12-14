import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from '../../common/constants/AppConfig';
import { SearchRepository } from '../repository/SearchRepository';

const MAX_WATCHED_ROOTS: number = 8;
const WATCH_DEBOUNCE_MS: number = 300;
// IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO
const WATCH_EVENTS: number = 0x00000100 | 0x00000200 | 0x00000040 | 0x00000080;

/**
 * 顶层高频目录浅层文件监听服务：
 * - 最多对 8 个根目录挂载非递归 `fileIo.createWatcher`；
 * - 300ms 合并防抖后调用 `SearchRepository.refreshDir(dir)` 写入 Rust Overlay；
 * - 若系统受限或挂载失败，静默降级为手动刷新 + 水合增量，不影响主功能。
 */
export class RootWatcherService {
  private watchers: Map<string, fileIo.Watcher> = new Map<string, fileIo.Watcher>();
  private debounceTimers: Map<string, number> = new Map<string, number>();
  private onChanged: () => void;

  constructor(onChanged: () => void) {
    this.onChanged = onChanged;
  }

  syncRoots(roots: string[]): void {
    this.stopAll();
    const targets: string[] = roots.slice(0, MAX_WATCHED_ROOTS);
    for (const dir of targets) {
      if (dir.length === 0) {
        continue;
      }
      try {
        const watcher: fileIo.Watcher = fileIo.createWatcher(dir, WATCH_EVENTS, () => {
          this.scheduleRefresh(dir);
        });
        watcher.start();
        this.watchers.set(dir, watcher);
      } catch (_err) {
        hilog.debug(LOG_DOMAIN, LOG_TAG, 'shallow watcher unavailable, degrade silently');
      }
    }
  }

  private scheduleRefresh(dir: string): void {
    const prev: number | undefined = this.debounceTimers.get(dir);
    if (prev !== undefined) {
      clearTimeout(prev);
    }
    const timer: number = setTimeout(() => {
      this.debounceTimers.delete(dir);
      SearchRepository.refreshDir(dir).then((changed: boolean) => {
        if (changed) {
          this.onChanged();
        }
      });
    }, WATCH_DEBOUNCE_MS) as number;
    this.debounceTimers.set(dir, timer);
  }

  stopAll(): void {
    this.debounceTimers.forEach((timer: number) => {
      clearTimeout(timer);
    });
    this.debounceTimers.clear();
    this.watchers.forEach((watcher: fileIo.Watcher) => {
      try {
        watcher.stop();
      } catch (_err) {
        // ignore
      }
    });
    this.watchers.clear();
  }
}
