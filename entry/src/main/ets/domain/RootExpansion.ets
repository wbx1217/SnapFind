/**
 * 把「根目录被勾选」展开成它的默认子目录。
 *
 * 根是容器而不是可选项：它天然是扫描起点，勾与不勾没有第二种含义。
 * 旧版本允许勾根（等价于"整个目录都要"），但界面会把它算成一个选择项，
 * 显示成「已选 1 个目录」。加载时统一展开成具体子目录，
 * 新旧数据走同一条路径，不需要在界面上再判断"这个勾要不要显示"。
 *
 * 不校验子目录是否真实存在：目录页与主页各自持有一部分上下文，
 * 若一处过滤、一处不过滤，两边算出的配置会不同，反而触发多余重扫。
 * 不存在的根在扫描时会被直接跳过，代价可以忽略。
 */
export function expandRootInclude(
  includes: string[], rootPath: string, defaults: string[]): string[] {
  if (rootPath.length === 0 || includes.indexOf(rootPath) < 0) {
    return includes;
  }
  return includes.filter((item: string) => item !== rootPath).concat(defaults);
}
