import { common } from '@kit.AbilityKit';
import { DefaultExclude } from '../common/constants/DefaultExcludes';
import { sameSelection } from '../domain/SelectionDiff';
import { AuthorizedRoot } from '../data/model/AuthorizedRoot';
import { DirNode } from '../data/model/DirNode';
import { TreeNode } from '../data/model/TreeNode';
import { DirectoryTreeRepository } from '../data/repository/DirectoryTreeRepository';
import { RootAuthStore } from '../data/repository/RootAuthStore';
import { ScanRootRepository } from '../data/repository/ScanRootRepository';
import { SelectionSnapshot, SelectionStore } from '../data/repository/SelectionStore';
import {
  AddExcludeCheck, BLOCK_SOURCE_CUSTOM, BLOCK_SOURCE_DEFAULT, BLOCK_SOURCE_SYSTEM, ExcludePolicy,
} from '../domain/ExcludePolicy';
import { SelectionModel } from '../domain/SelectionModel';
import { expandRootInclude } from '../domain/RootExpansion';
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

  private model: SelectionModel = new SelectionModel();
  private root: TreeNode | null = null;
  private authStore: RootAuthStore | null = null;
  private selectionStore: SelectionStore | null = null;
  private readonly defaultRepository: ScanRootRepository = new ScanRootRepository();
  /** 进入页面时的配置基线，用于判断是否真的有修改。 */
  private baseline: SelectionSnapshot | null = null;

  async initialize(context: common.UIAbilityContext): Promise<void> {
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
    this.customExcludeNames = snapshot.customExcludeNames;
    this.disabledDefaults = snapshot.disabledDefaults;
    // 与主页同一判据：提交过就尊重原有选择（哪怕是空），只有从未提交过才用默认目录。
    // 同时按当前授权根过滤，避免用户重新授权到其他目录后残留越界路径。
    if (snapshot.saved) {
      const validIncludes: string[] = snapshot.includes.filter(
        (p: string): boolean => SelectionModel.isUnder(p, authorized.path)
      );
      const validExcludes: string[] = snapshot.excludes.filter(
        (p: string): boolean => SelectionModel.isUnder(p, authorized.path)
      );
      this.model.load(validIncludes, validExcludes);
    } else {
      this.model.load(this.defaultRepository.defaultIncludes(authorized.path), []);
    }

    this.root = new TreeNode(authorized.path, authorized.label, 0, false, null);
    this.root.expanded = true;
    this.loadChildren(this.root);
    this.expandRootSelection(authorized.path);
    this.model.pruneByExcludedNames(authorized.path, this.effectiveNames());
    this.syncStatesAndSummary();
    this.rebuildVisible();
    // 记录基线：之后的 dirty 一律由「当前状态 vs 这份基线」算出。
    this.baseline = this.snapshotOf();
    this.ready = true;
  }

  // —— 展开与勾选 ——

  onExpand(node: TreeNode): void {
    // 根目录是固定的范围容器：它折叠起来整棵树就没了，没有第二种含义。
    // 根行在页面上也不再画展开箭头，这里加守卫防止误调用把树折没。
    if (node.depth === 0) {
      return;
    }
    if (node.expanded) {
      node.expanded = false;
      this.rebuildVisible();
      return;
    }
    node.expanded = true;
    if (!node.loaded) {
      this.loadChildren(node);
    }
    this.rebuildVisible();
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

  /**
   * 把「根被勾选」的历史数据展开成默认三个子目录。
   *
   * 根不再参与勾选，但旧版本保存过 includes=[根]（等价于"整个目录都要"）。
   * 直接忽略会丢掉用户的设置，所以按默认范围展开；原本针对根做的挖洞
   * 在归一化时会被自动清理（它们不再落在任何包含项之下）。
   */
  private expandRootSelection(rootPath: string): void {
    const includes: string[] = this.model.getIncludes();
    if (includes.indexOf(rootPath) < 0) {
      return;
    }
    this.model.load(
      expandRootInclude(includes, rootPath, this.defaultRepository.defaultIncludes(rootPath)),
      this.model.getExcludes()
    );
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
        (item: string) => item.toLowerCase() !== targetName.toLowerCase());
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
      (item: string) => item.toLowerCase() !== name.toLowerCase());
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
      this.customExcludeNames, this.model.includedSegmentNames(this.authorizedPath), this.newExcludeName);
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
    return ExcludePolicy.effectiveNames(this.disabledDefaults, this.customExcludeNames);
  }

  // —— 内部 ——

  /** 单目录超过一页时提示，避免用户以为目录是空的。 */
  private loadChildren(node: TreeNode): void {
    const names: string[] = this.effectiveNames();
    const rawDirs: DirNode[] = DirectoryTreeRepository.listDirs(node.path, names);
    const truncated: boolean = rawDirs.length > DirectoryTreeRepository.PAGE_LIMIT;
    const dirs: DirNode[] = truncated ? rawDirs.slice(0, DirectoryTreeRepository.PAGE_LIMIT) : rawDirs;
    // 系统固定排除目录（appdata / Trash / Recent）不可选，直接从目录树中隐藏，避免无意义的禁选提示。
    const visibleDirs: DirNode[] = dirs.filter((dir: DirNode): boolean =>
      ExcludePolicy.blockSource(dir.name, this.disabledDefaults, this.customExcludeNames) !== BLOCK_SOURCE_SYSTEM);
    const prefix: string = node.path.endsWith('/') ? node.path : `${node.path}/`;
    node.children = visibleDirs.map((dir: DirNode): TreeNode => {
      const effectiveBlocked: boolean = node.blocked || dir.blocked;
      const child: TreeNode = new TreeNode(`${prefix}${dir.name}`, dir.name, node.depth + 1, effectiveBlocked, node);
      child.checkState = rowState(this.model, child.path, child.blocked);
      return child;
    });
    node.hasChildren = node.children.length > 0;
    node.loaded = true;
    if (truncated) {
      this.message = `目录较多，每层仅显示前 ${DirectoryTreeRepository.PAGE_LIMIT} 项。`;
    }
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
