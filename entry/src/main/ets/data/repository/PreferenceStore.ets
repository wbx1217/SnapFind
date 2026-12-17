import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from '../../common/constants/AppConfig';
import { SortOrder } from '../../common/constants/SearchKinds';
import { decodeRecentSearches, encodeRecentSearches } from '../../domain/RecentSearchHistory';

const STORE_NAME: string = 'filesearch_prefs';
/** 显示数量（20/50/100/200）。 */
const KEY_DISPLAY_COUNT: string = 'display_count';
/** 排序方式，编码为 `field:asc`（如 `1:0` 表示按时间降序）。 */
const KEY_SORT_ORDER: string = 'sort_order';
/** 是否开启常用度（Frecency）排序加权。 */
const KEY_FRECENCY_ENABLED: string = 'frecency_enabled';
/** 是否已向用户展示过首次使用指南（含手动打开过）。 */
const KEY_ONBOARDING_GUIDE_SHOWN: string = 'onboarding_guide_shown';
/** 最近搜索历史（JSON 字符串数组）。 */
const KEY_RECENT_SEARCHES: string = 'recent_searches';

/**
 * 用户偏好的轻量持久化：只有「显示数量」和「排序方式」两项。
 *
 * 为什么不复用 SelectionStore：那个存的是目录勾选（业务数据，带 schema 版本），
 * 混在一起会让「清空目录选择」这类操作意外重置界面偏好。分开存、各自独立。
 *
 * 所有失败都吞掉只记日志：偏好读不出来就用默认值，不值得为此让应用起不来。
 */
export class PreferenceStore {
  private context: common.UIAbilityContext;
  private store: preferences.Preferences | null = null;
  /** 串行化异步写盘链，避免连续点击排序/条数时旧值后写覆盖新值。 */
  private saveChain: Promise<void> = Promise.resolve();

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  /** 打开 Preferences。失败返回 false，之后所有读都走默认值、写都静默失败。 */
  async initialize(): Promise<boolean> {
    try {
      this.store = await preferences.getPreferences(this.context, STORE_NAME);
      return true;
    } catch (err) {
      hilog.error(LOG_DOMAIN, LOG_TAG, `prefs open failed: ${JSON.stringify(err)}`);
      return false;
    }
  }

  /**
   * 读显示数量。缺键或值非法时返回默认值。
   *
   * 必须校验：老版本可能存过别的数值，或用户手改过文件。
   * 接受任意正整数（不限制在 20/50/100/200 里），因为以后加选项不该让旧值失效。
   */
  async readDisplayCount(fallback: number): Promise<number> {
    if (this.store === null) {
      return fallback;
    }
    try {
      const raw = await this.store.get(KEY_DISPLAY_COUNT, fallback);
      const n: number = typeof raw === 'number' ? raw : Number(raw);
      if (!Number.isFinite(n) || n <= 0 || n > 10000) {
        return fallback;
      }
      return Math.floor(n);
    } catch (err) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, `read display count failed`);
      return fallback;
    }
  }

  /** 读排序方式。缺键或解析失败时返回 fallback。 */
  async readSortOrder(fallback: SortOrder): Promise<SortOrder> {
    if (this.store === null) {
      return fallback;
    }
    try {
      const raw = await this.store.get(KEY_SORT_ORDER, '');
      if (typeof raw !== 'string' || raw.length === 0) {
        return fallback;
      }
      return SortOrder.decode(raw, fallback);
    } catch (err) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, `read sort order failed`);
      return fallback;
    }
  }

  async readFrecencyEnabled(fallback: boolean): Promise<boolean> {
    if (this.store === null) {
      return fallback;
    }
    try {
      const raw = await this.store.get(KEY_FRECENCY_ENABLED, fallback);
      return typeof raw === 'boolean' ? raw : fallback;
    } catch (_err) {
      return fallback;
    }
  }

  /** 读取是否已展示过首次使用指南。 */
  async readOnboardingGuideShown(fallback: boolean): Promise<boolean> {
    if (this.store === null) {
      return fallback;
    }
    try {
      const raw = await this.store.get(KEY_ONBOARDING_GUIDE_SHOWN, fallback);
      return typeof raw === 'boolean' ? raw : fallback;
    } catch (_err) {
      return fallback;
    }
  }

  /** 持久化「已展示首次使用指南」标志，与普通偏好共享串行写盘链。 */
  saveOnboardingGuideShown(shown: boolean): Promise<void> {
    if (this.store === null) {
      return Promise.resolve();
    }
    const target: preferences.Preferences = this.store;
    this.saveChain = this.saveChain.then(async () => {
      try {
        await target.put(KEY_ONBOARDING_GUIDE_SHOWN, shown);
        await target.flush();
      } catch (_err) {
        hilog.warn(LOG_DOMAIN, LOG_TAG, `save onboarding guide flag failed`);
      }
    });
    return this.saveChain;
  }

  /** 读取最近搜索词列表。 */
  async readRecentSearches(): Promise<string[]> {
    if (this.store === null) {
      return [];
    }
    try {
      const raw = await this.store.get(KEY_RECENT_SEARCHES, '');
      return typeof raw === 'string' ? decodeRecentSearches(raw) : [];
    } catch (_err) {
      return [];
    }
  }

  /** 串行持久化最近搜索词列表。 */
  saveRecentSearches(history: string[]): Promise<void> {
    if (this.store === null) {
      return Promise.resolve();
    }
    const target: preferences.Preferences = this.store;
    const encoded: string = encodeRecentSearches(history);
    this.saveChain = this.saveChain.then(async () => {
      try {
        await target.put(KEY_RECENT_SEARCHES, encoded);
        await target.flush();
      } catch (_err) {
        hilog.warn(LOG_DOMAIN, LOG_TAG, `save recent searches failed`);
      }
    });
    return this.saveChain;
  }

  /** 串行写偏好并 flush。失败静默：下次启动回到默认值，不影响当前会话。 */
  save(displayCount: number, order: SortOrder, frecencyEnabled: boolean = true): Promise<void> {
    if (this.store === null) {
      return Promise.resolve();
    }
    const target: preferences.Preferences = this.store;
    const encoded: string = order.encode();
    this.saveChain = this.saveChain.then(async () => {
      try {
        await target.put(KEY_DISPLAY_COUNT, displayCount);
        await target.put(KEY_SORT_ORDER, encoded);
        await target.put(KEY_FRECENCY_ENABLED, frecencyEnabled);
        await target.flush();
      } catch (_err) {
        hilog.warn(LOG_DOMAIN, LOG_TAG, `save prefs failed`);
      }
    });
    return this.saveChain;
  }
}
