import { hdsEffect } from '@kit.UIDesignKit';

/**
 * 鸿蒙 PC 原生 HDS 光影与追光统一工厂（基于 `@kit.UIDesignKit` `hdsEffect.HdsEffectBuilder`）：
 * - 系统控件（Menu / Dialog / Toast / Toggle）已通过 `module.json5` 的 `ohos.arkui.UIMaterial.state=enable`
 *   在 API 26 真机上自动启用官方沉浸光感；
 * - 业务正文区的关键按钮与卡片通过 `pointLight` 实现真实的鼠标/触控点光源追光与边缘羽化高光，
 *   全系 2in1 设备（API 20+）均可直接呈现细腻的高级光影质感。
 */
export class AppMaterial {
  private static buttonEffectCache: VisualEffect | undefined = undefined;
  private static pillEffectCache: VisualEffect | undefined = undefined;
  private static cardEffectCache: VisualEffect | undefined = undefined;

  /** 关键交互按钮：柔和点光源 + 边框与内容追光 + 按压渐变光影反馈。 */
  static lightButton(): VisualEffect | undefined {
    if (AppMaterial.buttonEffectCache === undefined) {
      try {
        AppMaterial.buttonEffectCache = new hdsEffect.HdsEffectBuilder()
          .pointLight({
            sourceType: hdsEffect.PointLightSourceType.SOFT,
            illuminatedType: hdsEffect.PointLightIlluminatedType.BORDER_CONTENT,
          })
          .pressShadow(hdsEffect.PressShadowType.BLEND_GRADIENT)
          .buildEffect();
      } catch (_err) {
        return undefined;
      }
    }
    return AppMaterial.buttonEffectCache;
  }

  /** 轻量胶囊 / 侧边栏项：柔和边缘追光，克制不喧宾夺主。 */
  static lightPill(): VisualEffect | undefined {
    if (AppMaterial.pillEffectCache === undefined) {
      try {
        AppMaterial.pillEffectCache = new hdsEffect.HdsEffectBuilder()
          .pointLight({
            sourceType: hdsEffect.PointLightSourceType.SOFT,
            illuminatedType: hdsEffect.PointLightIlluminatedType.BORDER,
          })
          .buildEffect();
      } catch (_err) {
        return undefined;
      }
    }
    return AppMaterial.pillEffectCache;
  }

  /** 关键卡片容器（结果卡、预览卡、目录分组卡）：柔和羽化边缘受光，光标经过附近即浮现细腻光边。 */
  static lightCard(): VisualEffect | undefined {
    if (AppMaterial.cardEffectCache === undefined) {
      try {
        AppMaterial.cardEffectCache = new hdsEffect.HdsEffectBuilder()
          .pointLight({
            sourceType: hdsEffect.PointLightSourceType.NONE,
            illuminatedType: hdsEffect.PointLightIlluminatedType.DEFAULT_FEATHERING_BORDER,
          })
          .buildEffect();
      } catch (_err) {
        return undefined;
      }
    }
    return AppMaterial.cardEffectCache;
  }
}
