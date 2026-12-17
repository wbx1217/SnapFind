import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from '../../common/constants/AppConfig';
import { AuthorizedRoot } from '../model/AuthorizedRoot';

const STORE_NAME: string = 'filesearch_auth';
const KEY_URI: string = 'root_uri';
const KEY_PATH: string = 'root_path';
const KEY_LABEL: string = 'root_label';

/** 授权根的本地持久化，只存 uri/path/label，不涉及任何文件内容。 */
export class RootAuthStore {
  private context: common.UIAbilityContext;
  private storePromise: Promise<preferences.Preferences> | null = null;
  private writeChain: Promise<void> = Promise.resolve();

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

  async load(): Promise<AuthorizedRoot | null> {
    try {
      const store: preferences.Preferences = await this.getStore();
      const uri: string = store.getSync(KEY_URI, '') as string;
      const rawPath: string = store.getSync(KEY_PATH, '') as string;
      const label: string = store.getSync(KEY_LABEL, '') as string;
      if (uri.length === 0 || rawPath.length === 0) {
        return null;
      }
      const path: string = rawPath.length > 1 ? rawPath.replace(/\/+$/, '') : rawPath;
      const root: AuthorizedRoot = { uri: uri, path: path, label: label };
      return root;
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `auth store load failed: ${e.code}`);
      return null;
    }
  }

  save(root: AuthorizedRoot): Promise<void> {
    const next: Promise<void> = this.writeChain.then(async (): Promise<void> => {
      try {
        const store: preferences.Preferences = await this.getStore();
        store.putSync(KEY_URI, root.uri);
        store.putSync(KEY_PATH, root.path);
        store.putSync(KEY_LABEL, root.label);
        await store.flush();
      } catch (err) {
        const e = err as BusinessError;
        hilog.error(LOG_DOMAIN, LOG_TAG, `auth store save failed: ${e.code}`);
      }
    });
    this.writeChain = next;
    return next;
  }

  /**
   * 清空本地授权记录并 flush。返回是否成功：
   * 撤销授权必须确认本地记录也删除了才算完成（P2-33 复审 P1），
   * 不能再像旧实现那样 catch 后静默 resolve，让上层误以为已清空、下次启动又读到旧记录。
   */
  clear(): Promise<boolean> {
    const next: Promise<boolean> = this.writeChain.then(async (): Promise<boolean> => {
      try {
        const store: preferences.Preferences = await this.getStore();
        store.deleteSync(KEY_URI);
        store.deleteSync(KEY_PATH);
        store.deleteSync(KEY_LABEL);
        await store.flush();
        return true;
      } catch (err) {
        const e = err as BusinessError;
        hilog.error(LOG_DOMAIN, LOG_TAG, `auth store clear failed: ${e.code}`);
        return false;
      }
    });
    this.writeChain = next.then((): void => {});
    return next;
  }
}
