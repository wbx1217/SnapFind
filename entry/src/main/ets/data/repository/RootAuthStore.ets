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

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  async load(): Promise<AuthorizedRoot | null> {
    try {
      const store: preferences.Preferences = await preferences.getPreferences(this.context, STORE_NAME);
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

  async save(root: AuthorizedRoot): Promise<void> {
    try {
      const store: preferences.Preferences = await preferences.getPreferences(this.context, STORE_NAME);
      await store.put(KEY_URI, root.uri);
      await store.put(KEY_PATH, root.path);
      await store.put(KEY_LABEL, root.label);
      await store.flush();
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `auth store save failed: ${e.code}`);
    }
  }

  async clear(): Promise<void> {
    try {
      const store: preferences.Preferences = await preferences.getPreferences(this.context, STORE_NAME);
      await store.delete(KEY_URI);
      await store.delete(KEY_PATH);
      await store.delete(KEY_LABEL);
      await store.flush();
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, `auth store clear failed: ${e.code}`);
    }
  }
}
