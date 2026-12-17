import { common } from '@kit.AbilityKit';
import { DefaultExclude } from '../common/constants/DefaultExcludes';
import { sameSelection } from '../domain/SelectionDiff';
import { AuthorizedRoot } from '../data/model/AuthorizedRoot';
import { DirNode } from '../data/model/DirNode';
import { TreeNode } from '../data/model/TreeNode';
import { DirListResult, DirectoryTreeRepository } from '../data/repository/DirectoryTreeRepository';
import { RootAuthStore } from '../data/repository/RootAuthStore';
import { ScanRootRepository } from '../data/repository/ScanRootRepository';
import { SelectionSnapshot, SelectionStore } from '../data/repository/SelectionStore';
import {
  AddExcludeCheck, asciiLowerCase, BLOCK_SOURCE_CUSTOM, BLOCK_SOURCE_DEFAULT, BLOCK_SOURCE_SYSTEM, ExcludePolicy,
} from '../domain/ExcludePolicy';
import { SelectionModel } from '../domain/SelectionModel';
import { migrateRootInclude, RootExpansionResult } from '../domain/RootExpansion';
import { rowState, STATE_CHECKED } from '../domain/TreeState';

// 三态常量归 domain 层，这里透出给页面，保持页面既有 import 不变。
export { STATE_CHECKED, STATE_PARTIAL, STATE_EMPTY } from '../domain/TreeState';

/** 取路径末级名字，用于名字级规则与勾选项的冲突判定。 */
export function leafName(path: string): string {
  const index: number = path.lastIndexOf('/');
  return index >= 0 ? path.substring(index + 1) : path;
}

/** 目录树页面的状态与交互：懒加载、三态勾选、排除名单开关与自定义项。 */
@ObservedV2
export class DirectoryTreeViewModel {
  @Trace visible: TreeNode[] = [];
  @Trace includes: string[] = [];
  /** 从已选范围里挖掉的子目录；列表里必须显示，否则用户看不到自己刚才的取消生效了。 */
  @Trace excludes: string[] = [];
  @Trace authorizedPath: string = '';
  @Trace rootLabel: string = '';
  @Trace checkedCount: number = 0;
  /** 顶层提示（权限缺失、目录截断、保存失败），在抽屉顶部可见区域展示。 */
  @Trace message: string = '';
  /** 自定义排除输入框的内联校验错误，编辑输入时自动清空。 */
  @Trace customExcludeError: string = '';
  @Trace customExcludeNames: string[] = [];
  @Trace disabledDefaults: string[] = [];
  @Trace newExcludeName: string = '';
  @Trace effectiveCount: number = 0;
  @Trace ready: boolean = false;
  @Trace hasAuthorizedRoot: boolean = false;
  /** 与进入页面时的基线有差异才为 true。不是「点过」而是「改成了什么」。 */
  @Trace dirty: boolean = false;
  /** 已展开的排除名单分组 id；默认为空，即全部分组收起。 */
  @Trace expandedGroups: string[] = [];
  /** 正在读取子目录的节点路径（用于行内/顶部加载态）。 */
  @Trace loadingPaths: string[] = [];
  /** 最近一次读取失败的节点路径与可读提示；成功后自动清除。 */
  @Trace loadErrorPath: string = '';
  @Trace loadErrorText: string = '';

  private model: SelectionModel = new SelectionModel();
  private root: TreeNode | null = null;
  private authStore: RootAuthStore | null = null;
  private selectionStore: SelectionStore | null = null;
  private readonly defaultRepository: ScanRootRepository = new ScanRootRepository();
  /** 进入页面时的配置基线，用于判断是否真的有修改。 */
  private baseline: SelectionSnapshot | null = null;
  private disposed: boolean = false;

  async initialize(context: common.UIAbilityContext): Promise<void> {
    this.disposed = false;
    this.authStore = new RootAuthStore(context);
    this.selectionStore = new SelectionStore(context);

    const authorized: AuthorizedRoot | null = await this.authStore.load();
    if (authorized === null) {
      this.hasAuthorizedRoot = false;
      this.message = '尚未授权目录，请先返回并选择个人目录。';
      this.ready = true;
      return;
    }
    this.hasAuthorizedRoot = true;
    this.authorizedPath = authorized.path;
    this.rootLabel = authorized.label;

    const snapshot: SelectionSnapshot = await this.selectionStore.load();
    this.disabledDefaults = snapshot.disabledDefaults;
    // 历史偏好里的非法排除名（超长/命中授权根上级段/重复/超量）先清理，避免冷启动整棵索引被误排除。
    this.customExcludeNames = ExcludePolicy.sanitizeCustomNames(
      snapshot.customExcludeNames, authorized.path, snapshot.disabledDefaults);
    if (this.customExcludeNames.length !== snapshot.customExcludeNames.length) {
      // 不静默吞掉历史无效项：提示用户已被清理，其余编辑与勾选保持原样。
      this.message = '已自动清理历史排除名单中不合法或超出上限的条目，请检查后保存。';
    }
    // 与主页同一判据：提交过就尊重原有选择（哪怕是空），只有从未提交过才用默认目录。
    // 同时按当前授权根过滤，避免用户重新授权到其他目录后残留越界路径。
    const defaults: string[] = this.defaultRepository.defaultIncludes(authorized.path);
    let validIncludes: string[] = [];
    let validExcludes: string[] = [];
    if (snapshot.saved) {
      validIncludes = snapshot.includes.filter(
        (p: string): boolean => SelectionModel.isUnder(p, authorized.path)
      );
      validExcludes = snapshot.excludes.filter(
        (p: string): boolean => SelectionModel.isUnder(p, authorized.path)
      );
    } else {
      validIncludes = defaults;
    }
    // 旧数据迁移：根被勾选 → 成对展开默认子目录并保留 root 级排除（P2-31）。
    const migrated: RootExpansionResult = migrateRootInclude(
      validIncludes, validExcludes, authorized.path, defaults);
    this.model.load(migrated.includes, migrated.excludes);

    this.root = new TreeNode(authorized.path, authorized.label, 0, false, null);
    this.root.expanded = true;
    await this.loadChildren(this.root);
    if (this.disposed) {
      return;
    }
    this.model.pruneByExcludedNames(authorized.path, this.effectiveNames());
    this.syncStatesAndSummary();
    this.rebuildVisible();
    // 记录基线：之后的 dirty 一律由「当前状态 vs 这份基线」算出。
    this.baseline = this.snapshotOf();
    this.ready = true;
  }

  /** 页面关闭时释放异步加载：迟到结果不再写回界面。 */
  dispose(): void {
    this.disposed = true;
    this.loadingPaths = [];
  }

  // —— 展开与勾选 ——

  onExpand(node: TreeNode): void {
    // 根目录是固定的范围容器：它折叠起来整棵树就没了，没有第二种含义。
    // 根行在页面上也不再画展开箭头，这里加守卫防止误调用把树折没。
    if (node.depth === 0) {
      return;
    }
    if (node.expanded) {
      if (!node.loaded) {
        if (this.isNodeLoading(node.path)) {
          return;
        }
        if (this.loadErrorPath === node.path) {
          // 读取失败后再点一次行 = 重试，而不是先折叠掉失败提示。
          this.loadChildren(node);
          return;
        }
      }
      node.expanded = false;
      this.rebuildVisible();
      return;
    }
    node.expanded = true;
    this.rebuildVisible();
    if (!node.loaded && !this.isNodeLoading(node.path)) {
      this.loadChildren(node);
    }
  }

  /**
   * 普通勾选。被名单挡住的节点由页面先走确认流程，再调 includeBlockedDirectory。
   *
   * 只改内存，不落盘：页面的「保存并返回」才提交，「返回」直接丢弃。
   * 若在这里即时写盘，用户就没法撤销本次编辑了。
   */
  onToggle(node: TreeNode): void {
    // 根目录是容器，不是可选项：它天然是扫描起点，勾与不勾没有第二种含义。
    // 允许勾选只会让「已选 1 个目录」这种把容器算成选择项的说法出现。
    if (node.depth === 0 || node.blocked) {
      return;
    }
    const next: boolean = rowState(this.model, node.path, node.blocked) !== STATE_CHECKED;
    this.model.toggle(node.path, next);
    this.syncStatesAndSummary();
    this.refreshDirty();
  }

  // —— 名字级排除与勾选的冲突 ——

  /** 该目录名被哪一类规则挡住：默认项 / 自定义项 / 未命中。 */
  blockSourceOf(name: string): string {
    return ExcludePolicy.blockSource(name, this.disabledDefaults, this.customExcludeNames);
  }

  isBlockedBySystem(name: string): boolean {
    return this.blockSourceOf(name) === BLOCK_SOURCE_SYSTEM;
  }

  isBlockedByDefault(name: string): boolean {
    return this.blockSourceOf(name) === BLOCK_SOURCE_DEFAULT;
  }

  /** 返回真正导致该节点被排除的目录名（自身优先，否则沿祖先向上查找）。 */
  blockingNameOf(node: TreeNode): string {
    let cur: TreeNode | null = node;
    while (cur !== null && cur.depth > 0) {
      if (this.blockSourceOf(cur.name).length > 0) {
        return cur.name;
      }
      cur = cur.parent;
    }
    return node.name;
  }

  /**
   * 用户确认把被排除的目录纳入索引：先关掉挡住它的那条规则（自身或上层祖先），若已解除排除再勾选。
   * 只关一条规则，其他同名来源不受影响。
   */
  includeBlockedDirectory(node: TreeNode): void {
    const targetName: string = this.blockingNameOf(node);
    const source: string = this.blockSourceOf(targetName);
    if (source === BLOCK_SOURCE_DEFAULT) {
      const item: DefaultExclude | null = ExcludePolicy.findDefault(targetName);
      if (item === null) {
        return;
      }
      if (!ExcludePolicy.containsName(this.disabledDefaults, item.name)) {
        const next: string[] = this.disabledDefaults.slice();
        next.push(item.name);
        this.disabledDefaults = next;
      }
    } else if (source === BLOCK_SOURCE_CUSTOM) {
      this.customExcludeNames = this.customExcludeNames.filter(
        (item: string) => asciiLowerCase(item) !== asciiLowerCase(targetName));
    } else {
      return;
    }
    this.refreshBlocked();
    if (!node.blocked) {
      this.model.toggle(node.path, true);
    }
    this.syncStatesAndSummary();
    this.refreshDirty();
  }

  // —— 排除名单 ——

  itemsInGroup(groupId: string): DefaultExclude[] {
    return ExcludePolicy.itemsInGroup(groupId);
  }

  isGroupExpanded(groupId: string): boolean {
    return this.expandedGroups.indexOf(groupId) >= 0;
  }

  toggleGroup(groupId: string): void {
    if (this.isGroupExpanded(groupId)) {
      this.expandedGroups = this.expandedGroups.filter((item: string) => item !== groupId);
      return;
    }
    const next: string[] = this.expandedGroups.slice();
    next.push(groupId);
    this.expandedGroups = next;
  }

  /** 分组摘要：收起时也要能看出这组有几项在生效。 */
  groupEnabledCount(groupId: string): number {
    let count: number = 0;
    for (const item of ExcludePolicy.itemsInGroup(groupId)) {
      if (this.isDefaultEnabled(item.name)) {
        count++;
      }
    }
    return count;
  }

  isDefaultEnabled(name: string): boolean {
    return ExcludePolicy.isDefaultEnabled(name, this.disabledDefaults);
  }

  /**
   * 开关某个默认项。关掉的记进 disabledDefaults，重新打开的从里面移除。
   * 放开排除不自动勾选：默认项是全局模板，放开后由用户自己在树上决定搜哪一支。
   */
  toggleDefault(name: string, enabled: boolean): void {
    const next: string[] = this.disabledDefaults.filter(
      (item: string) => asciiLowerCase(item) !== asciiLowerCase(name));
    if (!enabled) {
      next.push(name);
    } else {
      // 重新开启某条默认排除规则时，同步清理已选集合中命中该名字的目录，保持树显示与实际扫描一致。
      this.model.pruneByExcludedNames(this.authorizedPath, [name]);
    }
    this.disabledDefaults = next;
    this.refreshBlocked();
    this.syncStatesAndSummary();
    this.refreshDirty();
  }

  onNewExcludeNameChanged(value: string): void {
    this.newExcludeName = value;
    if (this.customExcludeError.length > 0) {
      this.customExcludeError = '';
    }
  }

  addCustomName(): void {
    const check: AddExcludeCheck = ExcludePolicy.checkAddCustom(
      this.customExcludeNames,
      this.model.includedSegmentNames(this.authorizedPath),
      this.newExcludeName,
      ExcludePolicy.ancestorSegmentsOf(this.authorizedPath),
      this.disabledDefaults);
    if (!check.ok) {
      this.customExcludeError = check.reason;
      return;
    }
    const nextCustom: string[] = this.customExcludeNames.slice();
    nextCustom.push(this.newExcludeName.trim());
    this.customExcludeNames = nextCustom;
    this.newExcludeName = '';
    this.customExcludeError = '';
    this.refreshBlocked();
    this.syncStatesAndSummary();
    this.refreshDirty();
  }

  removeCustomName(name: string): void {
    this.customExcludeNames = this.customExcludeNames.filter((item: string) => item !== name);
    this.refreshBlocked();
    this.syncStatesAndSummary();
    this.refreshDirty();
  }

  /** 当前真正传给引擎的名字集合，用于在界面上显示"生效 N 项"。 */
  effectiveNames(): string[] {
    const safeCustom: string[] = ExcludePolicy.sanitizeCustomNames(
      this.customExcludeNames, this.authorizedPath, this.disabledDefaults);
    return ExcludePolicy.effectiveNames(this.disabledDefaults, safeCustom);
  }

  // —— 内部 ——

  isNodeLoading(path: string): boolean {
    return this.loadingPaths.indexOf(path) >= 0;
  }

  /** 重试最近一次读取失败的目录（行内/顶部错误条的「重试」入口）。 */
  retryLoad(): void {
    if (this.disposed || this.loadErrorPath.length === 0 || this.root === null) {
      return;
    }
    const node: TreeNode | null = this.findNode(this.root, this.loadErrorPath);
    if (node === null) {
      this.loadErrorPath = '';
      this.loadErrorText = '';
      return;
    }
    node.expanded = true;
    this.rebuildVisible();
    this.loadChildren(node);
  }

  private findNode(node: TreeNode, path: string): TreeNode | null {
    if (node.path === path) {
      return node;
    }
    for (const child of node.children) {
      const found: TreeNode | null = this.findNode(child, path);
      if (found !== null) {
        return found;
      }
    }
    return null;
  }

  /**
   * 读取一层子目录。
   *
   * 先让出一帧让「读取中」状态上屏，再调用同步 N-API `listSubdirs`（当前原生未提供异步导出，
   * 真正读盘期间仍会占用 UI 线程——这是已知接口限制）；失败时不再伪装成空目录，
   * 而是保留展开态、记录 loadErrorPath 供行内与顶部错误条显示并支持重试（P2-35）。
   */
  private async loadChildren(node: TreeNode): Promise<void> {
    if (this.disposed || this.isNodeLoading(node.path)) {
      return;
    }
    const names: string[] = this.effectiveNames();
    this.loadingPaths = this.loadingPaths.concat([node.path]);
    // 替换 visible 数组以强制复用行重建：行内「读取中…」依赖路径数组变化及时上屏。
    this.rebuildVisible();
    if (this.loadErrorPath === node.path) {
      this.loadErrorPath = '';
      this.loadErrorText = '';
    }
    // 让出宏任务：先绘制展开箭头与“读取中”提示，不在点击当帧同步阻塞首帧。
    await new Promise<void>((resolve: () => void) => {
      setTimeout((): void => {
        resolve();
      }, 0);
    });
    if (this.disposed) {
      return;
    }
    const result: DirListResult = DirectoryTreeRepository.listDirs(node.path, names);
    this.loadingPaths = this.loadingPaths.filter((p: string) => p !== node.path);
    if (this.disposed) {
      return;
    }
    if (!result.ok) {
      this.loadErrorPath = node.path;
      this.loadErrorText = '子目录读取失败，请点击重试。';
      this.rebuildVisible();
      return;
    }
    const rawDirs: DirNode[] = result.dirs;
    const truncated: boolean = rawDirs.length > DirectoryTreeRepository.PAGE_LIMIT;
    const dirs: DirNode[] = truncated ? rawDirs.slice(0, DirectoryTreeRepository.PAGE_LIMIT) : rawDirs;
    // 系统固定排除目录（appdata / Trash / Recent）不可选，直接从目录树中隐藏，避免无意义的禁选提示。
    const visibleDirs: DirNode[] = dirs.filter((dir: DirNode): boolean =>
      ExcludePolicy.blockSource(dir.name, this.disabledDefaults, this.customExcludeNames) !== BLOCK_SOURCE_SYSTEM);
    const prefix: string = node.path.endsWith('/') ? node.path : `${node.path}/`;
    node.children = visibleDirs.map((dir: DirNode): TreeNode => {
      // blocked 统一由 ExcludePolicy（与 Rust 对齐的 ASCII 忽略大小写）重算，不直接信任原生 dir.blocked，
      // 避免非 ASCII 名（如 Ärger）在树上被误置灰而引擎实际仍会扫描（P2-32）。
      const ownBlocked: boolean = ExcludePolicy.blockSource(
        dir.name, this.disabledDefaults, this.customExcludeNames).length > 0;
      const effectiveBlocked: boolean = node.blocked || ownBlocked;
      const child: TreeNode = new TreeNode(`${prefix}${dir.name}`, dir.name, node.depth + 1, effectiveBlocked, node);
      child.checkState = rowState(this.model, child.path, child.blocked);
      return child;
    });
    node.hasChildren = node.children.length > 0;
    node.loaded = true;
    if (truncated) {
      this.message = `目录较多，每层仅显示前 ${DirectoryTreeRepository.PAGE_LIMIT} 项。`;
    }
    this.rebuildVisible();
  }

  /**
   * 名单变化只影响"是否置灰"，不影响目录是否存在。
   * 直接在内存中按 ExcludePolicy 重算已加载节点的 blocked（并向下继承给子孙），避免在 UI 线程同步读盘。
   */
  private refreshBlocked(): void {
    if (this.root === null) {
      return;
    }
    this.applyBlocked(this.root, false);
    this.effectiveCount = ExcludePolicy.visibleEffectiveCount(this.disabledDefaults, this.customExcludeNames);
  }

  private applyBlocked(node: TreeNode, parentBlocked: boolean): void {
    if (!node.loaded) {
      return;
    }
    for (const child of node.children) {
      const ownBlocked: boolean = ExcludePolicy.blockSource(
        child.name,
        this.disabledDefaults,
        this.customExcludeNames
      ).length > 0;
      child.blocked = parentBlocked || ownBlocked;
      this.applyBlocked(child, child.blocked);
    }
  }

  /** 仅同步已加载节点的 @Trace checkState 与顶栏计数，不重建 visible 数组，避免列表无谓重排。 */
  private syncStatesAndSummary(): void {
    if (this.root !== null) {
      this.applyCheckStates(this.root);
    }
    this.includes = this.model.getIncludes();
    this.excludes = this.model.getExcludes();
    this.checkedCount = this.includes.length;
    this.effectiveCount = ExcludePolicy.visibleEffectiveCount(this.disabledDefaults, this.customExcludeNames);
  }

  private applyCheckStates(node: TreeNode): void {
    if (node.depth > 0) {
      node.checkState = rowState(this.model, node.path, node.blocked);
    }
    if (!node.loaded) {
      return;
    }
    for (const child of node.children) {
      this.applyCheckStates(child);
    }
  }

  /** 仅在展开/折叠/初始化导致可见节点集合变化时重建扁平列表。 */
  private rebuildVisible(): void {
    const flat: TreeNode[] = [];
    if (this.root !== null) {
      this.collect(this.root, flat);
    }
    this.visible = flat;
  }

  /**
   * 已选范围的文字摘要。
   *
   * 只报「归一化后的根数」会让人困惑：勾了「个人」再取消其中三个子目录，根数永远是 1，
   * 看起来像点击失灵。所以有挖洞时必须把排除数一起说出来。
   */
  summary(): string {
    if (this.excludes.length === 0) {
      return `共 ${this.includes.length} 个目录被纳入索引`;
    }
    return `共 ${this.includes.length} 个目录，其中排除 ${this.excludes.length} 个子目录`;
  }

  /** 标题栏计数：有挖洞时同时报排除数，避免「怎么点都是 1」的错觉。 */
  countLabel(): string {
    if (this.excludes.length === 0) {
      return `已选 ${this.includes.length} 个目录`;
    }
    return `已选 ${this.includes.length} 个目录 · 排除 ${this.excludes.length}`;
  }

  /** 当前配置快照；saved 恒为 true，字段只用于与基线比较。 */
  private snapshotOf(): SelectionSnapshot {
    return {
      includes: this.model.getIncludes(),
      excludes: this.model.getExcludes(),
      customExcludeNames: this.customExcludeNames.slice(),
      disabledDefaults: this.disabledDefaults.slice(),
      saved: true,
    };
  }

  private hasChanges(): boolean {
    const base: SelectionSnapshot | null = this.baseline;
    if (base === null) {
      return false;
    }
    return !sameSelection({
      includes: this.model.getIncludes(),
      excludes: this.model.getExcludes(),
      customExcludeNames: this.customExcludeNames,
      disabledDefaults: this.disabledDefaults,
    }, base);
  }

  /**
   * 重算 dirty。
   *
   * 必须是「当前集合 vs 基线」的比对，不能一操作就置 true：
   * 用户勾了又取消、把开关关了又开回来，集合已回到原样，此时两个按钮
   * 若还认为有修改，就会弹「放弃未保存的修改」，实际上什么都没改。
   */
  private refreshDirty(): void {
    this.dirty = this.hasChanges();
  }

  private collect(node: TreeNode, out: TreeNode[]): void {
    out.push(node);
    if (!node.expanded) {
      return;
    }
    for (const child of node.children) {
      this.collect(child, out);
    }
  }

  /**
   * 提交本次修改。页面「保存并返回」调用，成功才允许离开。
   * 失败时保留页面与 dirty 状态，让用户能重试，而不是带着"以为保存了"的错觉返回。
   */
  async save(): Promise<boolean> {
    if (!this.ready || !this.hasAuthorizedRoot || this.selectionStore === null) {
      return false;
    }
    // 保存前整表校验：与 Rust 的 512 字节/1024 项上限及授权根上级段冲突校验保持一致，
    // 不合法时给出明确原因并保留全部编辑，绝不静默截断/丢弃（P3-13）。
    const validation: AddExcludeCheck = ExcludePolicy.validateCustomNames(
      this.customExcludeNames, this.disabledDefaults, this.authorizedPath);
    if (!validation.ok) {
      this.message = validation.reason;
      this.customExcludeError = validation.reason;
      return false;
    }
    const snapshot: SelectionSnapshot = this.snapshotOf();
    const ok: boolean = await this.selectionStore.save(snapshot);
    if (ok) {
      // 基线跟着前移：保存后继续编辑，dirty 依然只反映「相对已保存状态」的差异。
      this.baseline = snapshot;
      this.dirty = false;
      this.message = '';
    } else {
      this.message = '保存失败，请重试。';
    }
    return ok;
  }
}
