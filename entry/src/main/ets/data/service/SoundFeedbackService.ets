import { common } from '@kit.AbilityKit';
import { audio } from '@kit.AudioKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { media } from '@kit.MediaKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from '../../common/constants/AppConfig';

const SCAN_DONE_RAWFILE: string = 'scan_done.wav';

/**
 * 轻量桌面完成提示音服务（基于 MediaKit SoundPool）：
 * - 使用 `STREAM_USAGE_NOTIFICATION` 短音效池，不打断用户正在播放的音乐；
 * - 懒加载 `rawfile/scan_done.wav`（柔和 E5→B5 双音轻鸣，0.36s），首次播放后常驻内存零延迟复用；
 * - 所有异常静默降级并写 hilog，不影响任何搜索主流程。
 */
export class SoundFeedbackService {
  private readonly context: common.UIAbilityContext;
  private pool: media.SoundPool | null = null;
  private soundId: number = -1;
  private loaded: boolean = false;
  private loading: boolean = false;
  private pendingPlay: boolean = false;
  private released: boolean = false;
  /** 记录早于 pool.load() Promise resolve 就触发 loadComplete 的 soundId，消除竞态。 */
  private earlyLoadedIds: Set<number> = new Set<number>();

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  /** 播放一次轻柔的「扫描完成」提示音。 */
  playScanDone(): void {
    if (this.released) {
      return;
    }
    if (this.loaded && this.pool !== null && this.soundId >= 0) {
      this.playLoaded();
      return;
    }
    this.pendingPlay = true;
    if (!this.loading) {
      this.prepare();
    }
  }

  private async prepare(): Promise<void> {
    if (canIUse('SystemCapability.Multimedia.Media.SoundPool')
      && canIUse('SystemCapability.Multimedia.Audio.Core')) {
      this.loading = true;
      this.earlyLoadedIds.clear();
      let createdPool: media.SoundPool | null = null;
      try {
        const renderInfo: audio.AudioRendererInfo = {
          usage: audio.StreamUsage.STREAM_USAGE_NOTIFICATION,
          rendererFlags: 0,
        };
        const pool: media.SoundPool = await media.createSoundPool(1, renderInfo);
        createdPool = pool;
        if (this.released) {
          await this.disposePool(pool);
          return;
        }
        this.pool = pool;
        pool.on('loadComplete', (loadedId: number) => {
          if (this.released || this.pool !== pool) {
            return;
          }
          if (this.soundId < 0) {
            this.earlyLoadedIds.add(loadedId);
            return;
          }
          if (loadedId !== this.soundId) {
            return;
          }
          this.loaded = true;
          if (this.pendingPlay) {
            this.pendingPlay = false;
            this.playLoaded();
          }
        });
        pool.on('error', (err: BusinessError) => {
          hilog.warn(LOG_DOMAIN, LOG_TAG, `soundPool error: code=${err.code} msg=${err.message}`);
        });

        const rawFd = await this.context.resourceManager.getRawFd(SCAN_DONE_RAWFILE);
        try {
          if (this.released || this.pool !== pool) {
            return;
          }
          const id: number = await pool.load(rawFd.fd, rawFd.offset, rawFd.length);
          if (this.released || this.pool !== pool) {
            return;
          }
          this.soundId = id;
          if (this.earlyLoadedIds.has(id)) {
            this.earlyLoadedIds.delete(id);
            this.loaded = true;
            if (this.pendingPlay) {
              this.pendingPlay = false;
              this.playLoaded();
            }
          }
        } finally {
          try {
            await this.context.resourceManager.closeRawFd(SCAN_DONE_RAWFILE);
          } catch (_closeErr) {
            // ignore closeRawFd error
          }
        }
      } catch (err) {
        const e = err as BusinessError;
        hilog.warn(LOG_DOMAIN, LOG_TAG, `soundPool prepare skipped: code=${e.code} msg=${e.message}`);
        this.pendingPlay = false;
        this.loaded = false;
        this.soundId = -1;
        if (createdPool !== null && this.pool === createdPool) {
          this.pool = null;
          await this.disposePool(createdPool);
        }
      } finally {
        this.loading = false;
      }
    } else {
      this.pendingPlay = false;
    }
  }

  private async disposePool(pool: media.SoundPool): Promise<void> {
    try {
      pool.off('loadComplete');
      pool.off('error');
      await pool.release();
    } catch (_err) {
      // ignore release error
    }
  }

  private playLoaded(): void {
    if (this.pool === null || this.soundId < 0 || this.released) {
      return;
    }
    if (canIUse('SystemCapability.Multimedia.Audio.Core')) {
      try {
        const params: media.PlayParameters = {
          loop: 0,
          rate: audio.AudioRendererRate.RENDER_RATE_NORMAL,
          leftVolume: 0.75,
          rightVolume: 0.75,
          priority: 0,
        };
        this.pool.play(this.soundId, params).catch((err: BusinessError) => {
          hilog.warn(LOG_DOMAIN, LOG_TAG, `soundPool play failed: code=${err.code}`);
        });
      } catch (err) {
        const e = err as BusinessError;
        hilog.warn(LOG_DOMAIN, LOG_TAG, `soundPool play threw: code=${e.code}`);
      }
    }
  }

  /** 页面销毁时释放音频资源。 */
  release(): void {
    this.released = true;
    this.pendingPlay = false;
    this.loaded = false;
    const pool: media.SoundPool | null = this.pool;
    this.pool = null;
    this.soundId = -1;
    if (pool !== null) {
      try {
        pool.off('loadComplete');
        pool.off('error');
        pool.release().catch(() => {
          // ignore release error
        });
      } catch (_err) {
        // ignore
      }
    }
  }
}
