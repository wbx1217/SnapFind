/** 首次使用时的默认索引范围，仍是三个常用目录。 */
export class ScanRootRepository {
  static readonly DEFAULT_CHILDREN: string[] = ['Desktop', 'Documents', 'Download'];

  /** 由授权根派生默认勾选路径。 */
  defaultIncludes(rootPath: string): string[] {
    const paths: string[] = [];
    const base: string = rootPath.replace(/\/+$/, '');
    if (base.length === 0) {
      return paths;
    }
    for (const child of ScanRootRepository.DEFAULT_CHILDREN) {
      paths.push(`${base}/${child}`);
    }
    return paths;
  }
}
