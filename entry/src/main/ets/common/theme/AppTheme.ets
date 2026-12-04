/**
 * 应用主题令牌：只暴露「用途」，不暴露具体色值。
 *
 * 之前页面上散落 #FFFFFF / #0A59F7 / #6B7785 这类硬编码，深色模式会整屏白底，
 * 强调色也停在旧版蓝。这里统一收敛到系统语义色（sys.color.*），
 * 深浅色、壁纸取色、系统强调色全部由系统跟随，页面不再关心具体值。
 *
 * 分层约束：只做「颜色与尺寸的常量表」，不含逻辑，任何层都可以引用。
 */

/** 语义色板。命名按用途，不按颜色，避免换主题后名字说谎。 */
export class AppColor {
  /** 页面底色 */
  static readonly page: ResourceStr = $r('sys.color.background_primary');
  /** 卡片、浮层、列表容器底色 */
  static readonly surface: ResourceStr = $r('sys.color.comp_background_primary');
  /** 次级填充：搜索框、胶囊按钮、悬停背景 */
  static readonly fill: ResourceStr = $r('sys.color.comp_background_secondary');
  /** 更重的填充：分组块、禁用态底 */
  static readonly fillStrong: ResourceStr = $r('sys.color.comp_background_tertiary');

  /** 主文本 */
  static readonly textPrimary: ResourceStr = $r('sys.color.font_primary');
  /** 次要文本：路径、计数、说明 */
  static readonly textSecondary: ResourceStr = $r('sys.color.font_secondary');
  /** 三级文本：占位符、极弱提示 */
  static readonly textTertiary: ResourceStr = $r('sys.color.font_tertiary');
  /** 品牌色上的文本 */
  static readonly textOnBrand: ResourceStr = $r('sys.color.font_on_primary');
  /** 强调文本：选中项、链接 */
  static readonly textEmphasize: ResourceStr = $r('sys.color.font_emphasize');

  /** 品牌色：主按钮、选中态 */
  static readonly brand: ResourceStr = $r('sys.color.brand');
  /** 警示色：未保存提示 */
  static readonly warning: ResourceStr = $r('sys.color.warning');
  /** 危险色：放弃修改、移除 */
  static readonly alert: ResourceStr = $r('sys.color.alert');

  /** 主图标 */
  static readonly iconPrimary: ResourceStr = $r('sys.color.icon_primary');
  /** 次图标：展开箭头、行尾箭头 */
  static readonly iconSecondary: ResourceStr = $r('sys.color.icon_secondary');
  /** 强调图标：已选复选框 */
  static readonly iconEmphasize: ResourceStr = $r('sys.color.icon_emphasize');

  /** 分割线 */
  static readonly divider: ResourceStr = $r('sys.color.comp_divider');
  /** 悬停（2in1 鼠标必需） */
  static readonly hover: ResourceStr = $r('sys.color.interactive_hover');
  /** 选中底色 */
  static readonly select: ResourceStr = $r('sys.color.interactive_select');
}

/** 字号阶梯：只留 4 档，避免 20/18/15/14/13/12/11/10 八种字号各行其是。 */
export class AppText {
  /** 页面主标题 */
  static readonly title: number = 20;
  /** 区块标题 */
  static readonly section: number = 16;
  /** 正文、列表主文本 */
  static readonly body: number = 14;
  /** 辅助信息：路径、计数、备注 */
  static readonly caption: number = 12;
}

/** 间距阶梯：8 的倍数，统一留白节奏。 */
export class AppSpace {
  static readonly xs: number = 4;
  static readonly sm: number = 8;
  static readonly md: number = 12;
  static readonly lg: number = 16;
  static readonly xl: number = 20;
  static readonly xxl: number = 24;
}
