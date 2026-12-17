import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from '../../common/constants/AppConfig';
import { SelectionValues } from '../../domain/SelectionDiff';

const STORE_NAME: string = 'filesearch_selection';
const KEY_SCHEMA: string = 'schema';
const KEY_INCLUDES: string = 'includes';
const KEY_EXCLUDES: string = 'excludes';
const KEY_EXCLUDE_NAMES: string = 'exclude_names';
const KEY_DISABLED_DEFAULTS: string = 'disabled_defaults';
const KEY_SAVED: string = 'saved';
const SCHEMA_VERSION: string = '1';

/**
 * 勾选快照。
 * - includes / excludes：三态勾选归一化后的路径集合；
 * - customExcludeNames：用户自己添加的排除名；
 * - disabledDefaults：被用户关掉的默认排除项（只存差异，默认项升级后新项自动生效）；
 * - saved：是否被用户明确提交过。
 *
 * 为什么需要 saved：includes 与 excludes 可能同时为空（用户取消全部勾选），
 * 单看数组长度无法区分「没选过」和「选空了」。缺这个标记时，空选择会被当成
 * 首次使用而回落成默认三目录，用户明明清空了范围却看到又开始扫默认目录。
 */
export interface SelectionSnapshot extends SelectionValues {
  saved: boolean;
}

export function emptySnapshot(): SelectionSnapshot {
  return {
    includes: [],
    excludes: [],
    customExcludeNames: [],
    disabledDefaults: [],
    saved: false,
  };
}

function decodeStringList(raw: string, normalizePaths: boolean = false): string[] {
  const result: string[] = [];
  if (raw.length === 0) {
    return result;
  }
  let items: string[] = [];
  if (raw.startsWith('[')) {
    try {
      const parsed: Object = JSON.parse(raw) as Object;
      if (Array.isArray(parsed)) {
        for (const el of parsed as Object[]) {
          if (typeof el === 'string') {
            items.push(el);
          }
        }
      }
    } catch (_err) {
      items = raw.split('\n');
    }
  } else {
    // 兼容老版本 '\n' 拼接格式
    items = raw.split('\n');
  }
  const seen: Set<string> = new Set<string>();
  for (const item of items) {
    if (item.length === 0) {
      continue;
    }
    if (normalizePaths) {
      const collapsed: string = item.replace(/\/+/g, '/');
      const cleaned: string = collapsed.length > 1 ? collapsed.replace(/\/+$/, '') : collapsed;
      if (cleaned.length > 0 && !seen.has(cleaned)) {
        seen.add(cleaned);
        result.push(cleaned);
      }
    } else if (!seen.has(item)) {
      seen.add(item);
      result.push(item);
    }
  }
  return result;
}

/** 勾选结果、排除名单开关的本地持久化。 */
export class SelectionStore {
  private context: common.UIAbilityContext;
  private storePromise: Promise<preferences.Preferences> | null = null;
  private saveChain: Promise<void> = Promise.resolve();

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  private getStore(): Promise<preferences.Preferences> {
    if (this.storePromise === null) {
      this.storePromise = preferences.getPreferences(this.context, STORE_NAME).catch((err: Object) => {
        this.storePromise = null;
        throw err as Error;
      });
    }
    return this.storePromise;
  }

  async load(): Promise<SelectionSnapshot> {
    const snapshot: SelectionSnapshot = emptySnapshot();
    try {
      const store: preferences.Preferences = await this.getStore();
      const schema: string = store.getSync(KEY_SCHEMA, '') as string;
      if (schema !== SCHEMA_VERSION) {
        // 版本不一致时按空快照处理，由上层回落到默认目录与默认名单。
        return snapshot;
      }
      snapshot.includes = decodeStringList(store.getSync(KEY_INCLUDES, '') as string, true);
      snapshot.excludes = decodeStringList(store.getSync(KEY_EXCLUDES, '') as string, true);
      snapshot.customExcludeNames = decodeStringList(store.getSync(KEY_EXCLUDE_NAMES, '') as string);
      // 新增键缺省为空 → 全部默认项按自身 defaultEnabled 生效，老数据可直接沿用。
      snapshot.disabledDefaults = decodeStringList(store.getSync(KEY_DISABLED_DEFAULTS, '') as string);
      snapshot.saved = SelectionStore.readSaved(store, snapshot);
      return snapshot;
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `selection load failed: ${e.code}`);
      return snapshot;
    }
  }

  /**
   * 读取「是否提交过」。
   *
   * 老版本没有这个键，不能直接当 false：那样升级后用户已保存的勾选会被
   * 判成从未选过而重置为默认三目录。缺键时按旧判据推断——有选择就说明提交过。
   */
  private static readSaved(store: preferences.Preferences, snapshot: SelectionSnapshot): boolean {
    try {
      const raw: string = store.getSync(KEY_SAVED, '') as string;
      if (raw.length > 0) {
        return raw === '1';
      }
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(LOG_DOMAIN, LOG_TAG, `selection readSaved failed: ${e.code}`);
    }
    return snapshot.includes.length > 0 || snapshot.excludes.length > 0;
  }

  /**
   * 写盘并 flush。返回是否成功：目录页「保存并返回」要靠它决定能不能离开页面，
   * 静默失败会让用户以为改动已生效，回到主页却按旧配置扫描。
   */
  save(snapshot: SelectionSnapshot): Promise<boolean> {
    const task: Promise<boolean> = this.saveChain.then(async (): Promise<boolean> => {
      try {
        const store: preferences.Preferences = await this.getStore();
        store.putSync(KEY_SCHEMA, SCHEMA_VERSION);
        store.putSync(KEY_INCLUDES, JSON.stringify(snapshot.includes));
        store.putSync(KEY_EXCLUDES, JSON.stringify(snapshot.excludes));
        store.putSync(KEY_EXCLUDE_NAMES, JSON.stringify(snapshot.customExcludeNames));
        store.putSync(KEY_DISABLED_DEFAULTS, JSON.stringify(snapshot.disabledDefaults));
        store.putSync(KEY_SAVED, snapshot.saved ? '1' : '0');
        await store.flush();
        return true;
      } catch (err) {
        const e = err as BusinessError;
        hilog.error(LOG_DOMAIN, LOG_TAG, `selection save failed: ${e.code}`);
        return false;
      }
    });
    this.saveChain = task.then((): void => {});
    return task;
  }

  /**
   * 撤销目录授权时清空已持久化的范围/排除偏好。
   * 使用 emptySnapshot()（saved=false），下次重新授权同根时回到默认目录选择，
   * 不把撤销前的勾选与排除规则悄悄带回。
   */
  clear(): Promise<boolean> {
    return this.save(emptySnapshot());
  }
}
