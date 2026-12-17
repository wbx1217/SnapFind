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
  /** 次级页面底：设置页那种浅灰底，让白卡片浮起来 */
  static readonly pageAlt: ResourceStr = $r('sys.color.background_secondary');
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
  /** 成功色：扫描完成打勾、已复制确认 */
  static readonly success: ResourceStr = '#16A34A';
  /** 柔和绿点：已索引目录在线状态 */
  static readonly successSoft: ResourceStr = '#22C55E';
  /** 文件夹双色图标主/副色 */
  static readonly folderPrimary: ResourceStr = '#D97706';
  static readonly folderSecondary: ResourceStr = '#F59E0B';
  /** 警示色：未保存提示 */
  static readonly warning: ResourceStr = $r('sys.color.warning');
  /** 危险色：放弃修改、系统警示 */
  static readonly alert: ResourceStr = $r('sys.color.alert');
  /** 柔和高级红：删除菜单项、删除确认文字（参考 macOS / HarmonyOS 经典克制红，深浅色双佳） */
  static readonly danger: ResourceStr = '#E5484D';
  /** 半模态遮罩底色（base 浅底深色薄罩 / dark 更深黑罩，成对资源） */
  static readonly scrim: ResourceStr = $r('app.color.scrim_bg');
  /** 抽屉悬浮阴影（深浅色独立校准：浅色淡墨 / 深色更深投影） */
  static readonly sheetShadow: ResourceStr = $r('app.color.sheet_shadow');

  /** 主图标 */
  static readonly iconPrimary: ResourceStr = $r('sys.color.icon_primary');
  /** 次图标：展开箭头、行尾箭头 */
  static readonly iconSecondary: ResourceStr = $r('sys.color.icon_secondary');
  /** 强调图标：已选复选框 */
  static readonly iconEmphasize: ResourceStr = $r('sys.color.icon_emphasize');

  /** 分割线 */
  static readonly divider: ResourceStr = $r('sys.color.comp_divider');
  /** 极轻柔内嵌表面底色（路径框、辅助动作格等；深浅色成对资源，深色改用浅色叠层） */
  static readonly subtleSurface: ResourceStr = $r('app.color.subtle_surface_bg');
  /** 卡片与控件轻盈描边（通透克制；深浅色成对资源） */
  static readonly cardBorder: ResourceStr = $r('app.color.card_border');
  /** 空气感极轻投影（浅色淡墨 / 深色更深的黑色投影，保证深底上仍有层次） */
  static readonly cardShadow: ResourceStr = $r('app.color.card_shadow');
  /** 悬停（2in1 鼠标轻柔微亮；深浅色成对资源） */
  static readonly hover: ResourceStr = $r('app.color.hover_bg');
  /** 选中底色（清透品牌蓝微光；深色提高叠层透明度） */
  static readonly select: ResourceStr = $r('app.color.select_bg');
  /** 选中细边高光（深浅色成对资源） */
  static readonly selectBorder: ResourceStr = $r('app.color.select_border');
  /** 搜索结果行中性悬停底（深浅色双模式独立校准） */
  static readonly rowHover: ResourceStr = $r('app.color.row_hover_bg');
  /** 搜索结果行中性玻璃选中/聚焦底（深浅色双模式独立校准） */
  static readonly rowSelected: ResourceStr = $r('app.color.row_selected_bg');
  /** 中性磨砂玻璃细高光描边（深浅色双模式独立校准） */
  static readonly glassBorder: ResourceStr = $r('app.color.row_glass_border');
  /** 右键菜单滑动胶囊底色（深浅色双模式独立校准） */
  static readonly menuPill: ResourceStr = $r('app.color.menu_pill_bg');
}

/** 字号阶梯：统一收敛在 5 档，避免各处手写魔法数字。 */
export class AppText {
  /** 页面主标题 */
  static readonly title: number = 20;
  /** 区块标题 */
  static readonly section: number = 16;
  /** 正文、列表主文本 */
  static readonly body: number = 14;
  /** 辅助信息：路径、计数、备注 */
  static readonly caption: number = 12;
  /** 微标签：胶囊、徽章、紧凑提示 */
  static readonly micro: number = 11;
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

/**
 * 圆角阶梯。
 *
 * 圆角跟「控件高度的一半」或「固定档」走，不随手写 6/10/14：
 * 同类控件圆角不一致，是界面显得杂乱的第二大来源（第一是颜色）。
 */
export class AppRadius {
  /** 类型图标底：32 方形 */
  static readonly iconHolder: number = 8;
  /** 输入框 */
  static readonly field: number = 10;
  /** 分组卡片 */
  static readonly card: number = 12;
  /** 筛选胶囊：32 高的半圆 */
  static readonly pill: number = 16;
  /** 搜索框：40 高的半圆 */
  static readonly search: number = 20;
  /** 动作按钮：36 高的半圆 */
  static readonly button: number = 18;
  /** 三态勾选框 */
  static readonly checkBox: number = 6;
}

/** 控件尺寸与布局节奏。 */
export class AppSize {
  /** 内容区左右边界：搜索框、筛选条、列表行、标题统一用这个值对齐 */
  static readonly gutter: number = 20;
  /** 结果行高度：32 图标 + 两行文本 */
  static readonly row: number = 60;
  /**
   * 结果行悬停底的横向内缩。
   *
   * 悬停底色做成「内缩的圆角块」而不是通宽色带：通宽色带会把行画成一条灰条，
   * 和缩进的分割线各说各话；内缩块 + 圆角才像一行被「托起来」。
   * 行的内容缩进 = gutter(20) - rowHoverInset(8) = 12，图标仍对齐搜索框。
   */
  static readonly rowHoverInset: number = 8;
  /** 类型图标底边长 */
  static readonly iconHolder: number = 32;
  /** 树行 / 设置行高度 */
  static readonly treeRow: number = 44;
  /** 三态勾选框边长 */
  static readonly checkBox: number = 20;
  /** 缩进步长 */
  static readonly indent: number = 20;
  /**
   * 首页头部（搜索区 + 筛选条）总高。
   *
   * 全部由固定尺寸相加：12 上留白 + 40 搜索框 + 12 下留白 + 48 筛选条 = 112。
   * 不靠运行时测量——组件测量只回调一次时会拿到半成品高度，
   * 结果列表的让位量会少 48，首行被筛选条压掉半个字。
   */
  static readonly searchHeader: number = 112;
}
