import { fileIo } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from '../../common/constants/AppConfig';
import { SearchRepository } from '../repository/SearchRepository';

const MAX_WATCHED_ROOTS: number = 8;
const WATCH_DEBOUNCE_MS: number = 300;
const REFRESH_ALL_COOLDOWN_MS: number = 1500;
// IN_CLOSE_WRITE | IN_MOVED_FROM | IN_MOVED_TO | IN_CREATE | IN_DELETE
const WATCH_EVENTS: number = 0x00000008 | 0x00000040 | 0x00000080 | 0x00000100 | 0x00000200;

/** 只取错误码：日志绝不包含用户根目录绝对路径（隐私红线 P2-34）。 */
function errorCodeOf(err: Object): number {
  const e = err as BusinessError;
  return typeof e.code === 'number' && Number.isFinite(e.code) ? e.code : -1;
}

/**
 * 顶层高频目录浅层文件监听服务：
 * - 最多对 8 个根目录（优先桌面/文档/下载）挂载非递归 `fileIo.createWatcher`；
 * - 300ms 合并防抖后调用 `SearchRepository.refreshDir(dir)` 写入 Rust Overlay；
 * - 在窗口重新获焦/回前台时通过 `refreshAllNow()` 兜底浅层刷新，解决鸿蒙 PC hmdfs 跨进程复制不触发 inotify 的场景。
 *
 * 代次（generation）守卫：`syncRoots`/`stopAll` 会推进代次；旧代次的 watcher 回调、防抖定时器、
 * 以及停止前已发出的 `refreshDir` Promise 完成后都不得再触发 `onChanged`，避免范围变更后
 * 旧根的一次迟到回调把已失效范围的刷新结果带回来。
 *
 * 日志纪律：仅记录数量与错误码，不拼接任何目录/路径。
 */
export class RootWatcherService {
  private watchers: Map<string, fileIo.Watcher> = new Map<string, fileIo.Watcher>();
  private debounceTimers: Map<string, number> = new Map<string, number>();
  private watchedRoots: string[] = [];
  private lastRefreshAllAt: number = 0;
  private generation: number = 0;
  private onChanged: () => void;

  constructor(onChanged: () => void) {
    this.onChanged = onChanged;
  }

  syncRoots(roots: string[]): void {
    this.stopAll();
    const targets: string[] = roots.filter((d: string): boolean => d.length > 0).slice(0, MAX_WATCHED_ROOTS);
    this.watchedRoots = targets;
    const generation: number = this.generation;
    let mounted: number = 0;
    for (const dir of targets) {
      try {
        const watcher: fileIo.Watcher = fileIo.createWatcher(dir, WATCH_EVENTS, () => {
          if (generation !== this.generation) {
            return;
          }
          this.scheduleRefresh(dir, generation);
        });
        watcher.start();
        this.watchers.set(dir, watcher);
        mounted++;
      } catch (err) {
        hilog.warn(LOG_DOMAIN, LOG_TAG,
          `shallow watcher unavailable (code=${errorCodeOf(err as Object)}), fallback to focus refresh`);
      }
    }
    hilog.info(LOG_DOMAIN, LOG_TAG, `rootWatcher synced: ${mounted}/${targets.length} watchers mounted`);
  }

  /** 回前台或搜索框重新获焦时浅层刷新高频根目录（带 1.5s 节流，后台异步不阻塞 UI）。 */
  refreshAllNow(force: boolean = false): void {
    if (this.watchedRoots.length === 0) {
      return;
    }
    const now: number = Date.now();
    if (!force && now - this.lastRefreshAllAt < REFRESH_ALL_COOLDOWN_MS) {
      return;
    }
    this.lastRefreshAllAt = now;
    const generation: number = this.generation;
    const targets: string[] = this.watchedRoots.slice();
    Promise.all(targets.map((dir: string): Promise<boolean> => SearchRepository.refreshDir(dir)))
      .then((results: boolean[]) => {
        if (generation !== this.generation) {
          return;
        }
        if (results.some((changed: boolean): boolean => changed)) {
          this.onChanged();
        }
      })
      .catch((err: Object) => {
        if (generation === this.generation) {
          hilog.warn(LOG_DOMAIN, LOG_TAG, `shallow refresh failed (code=${errorCodeOf(err)})`);
        }
      });
  }

  private scheduleRefresh(dir: string, generation: number): void {
    if (generation !== this.generation) {
      return;
    }
    const prev: number | undefined = this.debounceTimers.get(dir);
    if (prev !== undefined) {
      clearTimeout(prev);
    }
    const timer: number = setTimeout(() => {
      this.debounceTimers.delete(dir);
      if (generation !== this.generation) {
        return;
      }
      SearchRepository.refreshDir(dir).then((changed: boolean) => {
        if (generation === this.generation && changed) {
          this.onChanged();
        }
      }).catch((err: Object) => {
        if (generation === this.generation) {
          hilog.warn(LOG_DOMAIN, LOG_TAG, `shallow refresh failed (code=${errorCodeOf(err)})`);
        }
      });
    }, WATCH_DEBOUNCE_MS) as number;
    this.debounceTimers.set(dir, timer);
  }

  stopAll(): void {
    // 推进代次：令所有已排队的防抖回调、watcher 回调和在途 refreshDir 结果全部失效。
    this.generation++;
    this.watchedRoots = [];
    this.lastRefreshAllAt = 0;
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
