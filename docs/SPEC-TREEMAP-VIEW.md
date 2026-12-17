# Spec：闪搜（SnapFind）空间分布视图（Squarified Treemap）

> **文档角色**：正式技术规格与分阶段实施计划书（供实现方按里程碑开发、审核方逐阶段验收）。  
> **视觉与交互基准原型**：[snapfind_treemap_prototype.html](file:///C:/Users/wbx/.gemini/antigravity/brain/c60e6c14-5d44-48ab-b040-344ad6eea5a2/snapfind_treemap_prototype.html)  
> **算法参考源**：`D:\RustProject\disktree-main\crates\disktree-core\src\treemap.rs`（MIT License，移植/改写时须在文件头保留 MIT 版权归属说明）

---

## 1. 目标与边界（Scope & Non-Goals）

### 1.1 目标（In Scope）
1. 在闪搜 2in1 主工作台新增 **「空间分布（Treemap）」视图模式**，与现有 **「搜索列表」** 无缝切换。
2. **零二次扫描、零额外落盘缓存**：Rust 侧直接基于内存中的 `IndexStore` 实时聚合目录树并执行 **Squarified Treemap** 布局计算。
3. **高性能、高质感渲染**：ArkUI 侧使用 `Canvas`（`CanvasRenderingContext2D`）直接绘制，100% 对齐闪搜现有深浅色与文件类型语义色板，具备分层磨砂玻璃质感、鼠标跟随扫光、下钻缩放与指标形变动效。
4. **极致 2in1 交互体验**：
   - 支持 **鼠标滚轮以光标为中心连续缩放**，放大过阈值自动穿层进入目录，缩小到 `1.0×` 后继续下滚自动退回上一层；
   - 复用左侧 `SearchSidebar`（智能分类聚焦高亮 + 已索引目录切换）与现有 `ResultContextMenu`（打开文件/文件夹、快速预览、打开目录、复制路径、分享）；
   - 右侧提供 **可折叠详情栏**（多色类型构成条 + Top 子项与画布双向悬停联动）；
   - 键位提示收敛至左下角，**不新增底部状态栏**。

### 1.2 非目标（Non-Goals，严禁越界实现）
- ❌ 本视图不提供应用内删除 / 移动到回收站 / 复制文件 / 批量清理功能（保持只读分析；删除与复制文件由主工作台与全局快搜提供，Treemap 通过 `ResultContextMenu` 的能力开关 `allowDelete=false` / `allowCopyFile=false` 隐藏这两项，避免出现点了没反应的死菜单）。
- ❌ 不引入 SQLite / Protobuf 额外缓存，不重写扫描器。
- ❌ 不修改 `MetaCell` 内存布局（继续沿用逻辑 `size`，不采集 `st_blocks`）。
- ❌ 不实现 SSH 远程目录或整盘 `df` 剩余空间统计。
- ❌ 不使用 ArkUI 声明式组件树（`ForEach`/`Stack`）堆叠 Treemap 瓦片。

---

## 2. 整体架构与模块划分

```text
IndexStore (Rust 内存索引: dirs / dir_offsets / dir_docs / entries / metas)
    │
    ▼  [按 scan_gen + meta_done 缓存聚合树，避免 resize 重复聚合]
native/src/treemap.rs (DirTreeCache + Squarified 布局 + Others 合并 + Top/类型汇总)
    │
    ▼  [单次同步 N-API 调用，返回扁平可见 Tile[] (通常 200~800 项)]
native/src/napi_api.rs::compute_treemap  ──▶  libfilesearch.so / index.d.ts
    │
    ▼
entry/src/main/ets/data/native/SearchEngineBridge.ets::computeTreemap()
    │
    ├──▶ domain/TreemapViewport.ets      (纯 TS：连续缩放相机、穿层阈值、hitTest、面包屑)
    ├──▶ viewmodel/TreemapViewModel.ets  (@ObservedV2：视图状态、防抖重算、与 SearchViewModel 联动)
    │
    ▼
UI 层（ArkUI V2）
    ├── pages/Index.ets                  (顶栏模式切换、快捷键路由、搜索框复用)
    ├── components/SearchSidebar.ets     (复用智能分类/目录，空间模式下左下角展示键位卡片)
    ├── components/TreemapCanvas.ets     (Canvas 2D 分层材质绘制、动效循环、滚轮/鼠标/右键交互)
    └── components/TreemapInspector.ets  (可折叠右侧详情栏：多色构成条 + Top 子项双向联动)
```

---

## 3. Rust 引擎与 N-API 接口契约

### 3.1 新增模块：`native/src/treemap.rs`

1. **目录聚合缓存（`TreemapCache`）**：
   - 在 `SearchEngine` 中持有 `Mutex<Option<TreemapCache>>`。
   - 缓存键：`(store_ptr_or_gen: u64, meta_done: u32, roots_hash: u64)`。仅当扫描代次变化、或校准进度 `meta_done` 变化超过一定步长（或校准结束）时重建聚合树；窗口 Resize、切换下钻目录、切换 `metric`/`max_depth` **全部命中缓存，O(可见节点) 毫秒级完成**。
   - **多根目录处理**：构造虚拟根节点 `path = ""`（名称 `"全部目录"`），其直接子节点为当前 `config.roots` 中存在于索引里的各个根目录。
   - **单文件/子目录聚合**：遍历 `IndexStore::entries` + `metas[idx].load()`：
     - 文件条目：累加 `bytes`、`files = 1`、对应 `kind` 的 `kind_bytes[kind_slot]`；
     - 目录条目：沿父路径向上汇总 `bytes`、`files`、`kind_bytes`（注意不要把目录自身 `st_size` 当文件内容重复累加，目录体积 = 子孙文件体积之和）；
     - 每个目录计算主类型 `dominant_kind`（`kind_bytes` 最大的那个 `kind` 掩码）。

2. **Squarified Treemap 算法**：
   - 实现 Bruls / Huizing / van Wijk 算法（参考 `disktree-core/src/treemap.rs`）：
     - 输入：`root_path`（空串代表虚拟根）、`width`/`height`（vp 逻辑像素）、`max_depth`（clamp `1..=4`）、`metric`（`0 = Bytes`, `1 = Files`）。
     - 布局参数：
       - `padding_outer = 4.5`、`padding = 2.0`、`min_tile = 6.0`、`max_children = 96`
       - `header = 26.0`（`depth == 0` 且可细分目录）、`header_inner = 20.0`（`depth >= 1` 且可细分目录）
     - **尾部聚合**：单目录正值子节点超过 `max_children` 时，将尾部合并为 1 个 `is_others = true` 瓦片，保留 `others_count` 与合并后的 `bytes`/`files`，不丢面积也不爆数量。
     - **零值退化处理**：阶段 2 校准刚开始时若 `metric == Bytes` 且当前目录总字节为 `0`（文件全未 stat），直接返回 `total_bytes = "0"` 并在结果中带 `calibrating = true`，不产生 `NaN`/`Infinity` 坐标。

3. **附加汇总（减少前端重复计算）**：
   - 在同一次调用中返回 `current_root` 的摘要信息：
     - `root_name`、`root_path`、`total_bytes`（十进制字符串）、`total_files`、`kind_bytes`（6 大类型字节数组，供右侧多色构成条使用）、`top_children`（当前目录按 `metric` 降序前 8 项，供右侧详情栏使用）。

### 3.2 N-API 接口：`native/src/napi_api.rs` & `index.d.ts`

> **硬性规则**：所有 64 位字节数一律用 **十进制 `String`** 传出（与 `JsSearchHit.size` 一致），**禁止**使用 `u64` 直接映射 JS `BigInt`。

```ts
// entry/src/main/cpp/types/libfilesearch/index.d.ts 新增声明

export interface TreemapKindStat {
  kind: number;      // SearchKinds 掩码（KIND_DOCUMENT / KIND_IMAGE / ...）
  bytes: string;     // 十进制字节数字符串
  files: number;
}

export interface TreemapTile {
  id: string;        // 稳定唯一键（真实节点用 path，Others 用 `${parentPath}::others`）
  name: string;
  path: string;      // 完整路径；Others 节点为父目录路径
  parentPath: string;
  isDir: boolean;
  isOthers: boolean;
  othersCount: number;
  kind: number;      // 文件为自身 kind，目录为 dominant_kind
  bytes: string;     // 十进制字节数字符串
  files: number;
  depth: number;     // 0..(maxDepth-1)
  subdivided: boolean;
  x: number;
  y: number;
  w: number;
  h: number;
  hasHeader: boolean;
  hx: number;
  hy: number;
  hw: number;
  hh: number;
}

export interface TreemapTopItem {
  name: string;
  path: string;
  isDir: boolean;
  kind: number;
  bytes: string;
  files: number;
}

export interface TreemapResult {
  rootPath: string;
  rootName: string;
  totalBytes: string;
  totalFiles: number;
  calibrating: boolean;
  tiles: TreemapTile[];
  kindStats: TreemapKindStat[];
  topChildren: TreemapTopItem[];
}

export function computeTreemap(
  rootPath: string,
  width: number,
  height: number,
  maxDepth: number,
  metric: number,     // 0 = bytes, 1 = files
): TreemapResult;
```

- **输入防御**：`width`/`height` 非有限数或 `<= 0` 直接返回空结果（上限 clamp `16384`）；`rootPath` 非空时须通过 `is_valid_abs_path` 校验（拦截 `..` 和 `\0`）。
- **隐私红线**：`treemap.rs` 与 `napi_api.rs` 的日志中**严禁**输出任何文件路径或文件名。

---

## 4. ArkTS 领域层与状态管理

### 4.1 纯领域模块：`entry/src/main/ets/domain/TreemapViewport.ets`
不依赖任何 ArkUI / Kit API，可直接被 `tools/domain-guard` 运行单元测试：
- **相机模型**：`ViewTransform { scale: number; ox: number; oy: number }`，恒等式 `screen = (base - origin) * scale`。
- **核心纯函数**：
  - `clampView(v, w, h, maxScale)`：约束 `scale ∈ [1.0, maxScale]` 及 `ox/oy` 不越界；
  - `zoomAt(v, sx, sy, factor, w, h, maxScale)`：保持光标下方 `base` 点不动；
  - `screenToBase(v, sx, sy)`：将画布逻辑坐标映射回未缩放布局坐标；
  - `hitTestTile(tiles, bx, by)`：倒序遍历 `tiles`，命中叶子或父目录标题带；
  - `findDeepestDirTile(tiles, bx, by)`：供滚轮穿层定位光标下的最深目录；
  - `buildBreadcrumbs(rootPath, indexedRoots)`：将绝对路径拆成可点击的面包屑数组（首项固定为「全部目录」`""`）；
  - `tileMatchesQuery(tile, queryLower, activeMask)`：判断瓦片是否命中当前搜索词与左侧智能分类。

### 4.2 状态视图模型：`entry/src/main/ets/viewmodel/TreemapViewModel.ets`
- `@ObservedV2` 类，持有：
  - `@Trace currentRootPath: string = ''`
  - `@Trace metric: number = 0`（`0` 体积 / `1` 文件数）
  - `@Trace maxDepth: number = 3`（`1..4`）
  - `@Trace tiles: TreemapTile[] = []`
  - `@Trace kindStats: TreemapKindStat[] = []`
  - `@Trace topChildren: TreemapTopItem[] = []`
  - `@Trace totalBytes: string = '0'` / `@Trace totalFiles: number = 0` / `@Trace calibrating: boolean = false`
  - `@Trace selectedTile: TreemapTile | null = null`
  - `@Trace hoveredId: string = ''`
  - `@Trace inspectorVisible: boolean = true`（宽窗默认展开，`< 980vp` 自动收起，支持用户手动开关）
- **刷新联动**：
  - 监听或响应 `SearchViewModel` 的扫描/校准状态更新：处于空间分布模式且后台 `calibrating` 时，按节流节奏（每 `1500ms` 以及校准结束瞬间）自动重新调用 `computeTreemap`，避免卡顿同时让进度实时可见；
  - 切换 `currentRootPath` / `metric` / `maxDepth` / 视口尺寸时触发重算，并通过回调通知 `TreemapCanvas` 启动对应动效（`zoomIn` / `zoomOut` / `morph`）。

---

## 5. ArkUI 界面、材质与交互规范

### 5.1 顶栏与导航整合（`pages/Index.ets` & `components/SearchSidebar.ets`）
- **模式切换胶囊**：放在顶栏左侧区域（与侧边栏开关并排，总宽仍严格对齐结果列左缘 `topbarLeftWidth()`，高度统一 `32vp`）：`[ 搜索列表 | 空间分布 ]`。
- **搜索框复用**：在空间分布模式下，顶栏搜索框提示语切为 `在空间分布中过滤高亮...`，输入关键词**实时在画布中聚光高亮匹配块、暗化非匹配块**（不切回列表，也不重算布局）。
- **左侧边栏复用**：
  - 点击「智能分类」项（文档/图片/视频/音频/代码/压缩包）：在空间分布模式下同步高亮对应类型瓦片（再点一次或点「全部文件」取消）；
  - 点击「已索引目录」项：直接切换 `currentRootPath` 并触发平滑缩放；
  - 空间分布模式下，左侧边栏底部显示紧凑 **「快捷操作」键位卡片**（`滚轮上/下`、`单击`、`双击/Enter`、`右键`、`Space`、`Backspace`），**不加底部状态栏**。

### 5.2 核心画布：`components/TreemapCanvas.ets`
- **双色板 100% 对齐**：
  - 严格复用 [FileKindIcon.ets](file:///d:/Harmony/file-search/fileSearch_ohos/entry/src/main/ets/common/util/FileKindIcon.ets#L24-L65) 的 6 大类型主色（文档 `#2563EB`、图片 `#10B981`、视频 `#8B5CF6`、音频 `#EC4899`、代码 `#06B6D4`、压缩包 `#EA580C`、其他 `#64748B`），并根据当前深浅色模式（监听 `ConfigurationConstant.ColorMode`）切换浅/深三段亚克力色阶（详见原型 `CATEGORIES` 定义）。
- **材质层次**：
  1. **画布底板**：柔和多点环境微光背景（避免死板纯灰）；
  2. **父目录容器（`subdivided === true`）**：中性半透明磨砂卡片 + 外层极轻悬浮投影 + 顶部 1px 高光边 + 标题带左侧语义小色点；
  3. **叶子瓦片（`subdivided === false`）**：三段斜向柔和渐变 + 内部径向微光（Cushion）+ 顶部 1px 高光边 + 底部 1px 微暗倒角 + **鼠标悬停块跟随光标的径向扫光**；
  4. **悬停聚光灯**：悬停时非目标叶子块轻微降不透明度退让（~12%–16%），平滑插值过渡。
- **3 组动效（使用 `displaySync` / `setInterval(16)` 驱动帧循环，静止时零帧刷新！）**：
  - **下钻 / 返回缩放**（`250ms easeOutCubic`）：双击或滚轮穿层进入目录时，该目录块从原屏幕位置放大铺满视口；返回时反向缩小归位；
  - **指标 / 深度切换形变**（`280ms easeInOutCubic`）：按 `tile.id` 匹配旧矩形与新矩形做插值滑移；
  - **相机平滑插值**：滚轮缩放时 `view` 向 `targetView` 平滑逼近（`lerp 0.26`），收敛后立即停止动画循环，**严禁空转耗电**。
- **滚轮穿层交互（`onAxisEvent`）**：
  - 监听 `AxisEvent` 垂直滚轮分量（注意区分鼠标滚轮与触控板细腻滚动的步长归一化）；
  - 向上滚动：以光标为中心放大；超过 `1.85×` 且光标下存在子目录时，自动触发下钻进入该目录并进入 `320ms` 冷却防连跳；
  - 向下滚动：平滑缩小；若已在 `1.0×` 且继续向下滚动累积超过阈值，自动退回上一层父目录；
  - 放大态（`scale > 1.03`）在面包屑旁显示 `1.x× 重置` 小胶囊，点击或按 `0` / `Esc` 归位。
- **右键菜单与预览复用（只读）**：
  - 右键点击瓦片：选中该瓦片，将 `TreemapTile` 映射为 `ResultItem`（或最小菜单载荷），复用现有 [ResultContextMenu.ets](file:///d:/Harmony/file-search/fileSearch_ohos/entry/src/main/ets/components/ResultContextMenu.ets) 与 `FileActionService`（打开文件/文件夹、快速预览、打开目录、复制路径、分享）；Treemap 只读分析，**不提供「复制文件」与「删除/移入回收站」**（`ResultContextMenu` 的 `allowDelete` / `allowCopyFile` 能力开关置 `false`，空组整组省略）；`isOthers === true` 瓦片仅支持进入父目录或无操作，不弹文件动作。
- **2in1 键盘规范（严格遵守 AGC 兼容性要求）**：
  - 仅在 `!searchInputFocused && !customExtFocused` 且 **无 `Ctrl` / `Alt` / `Meta` 修饰键** 时响应：`Backspace` 返回上一层、`Enter` 下钻目录或打开文件、`Space` 触发快速预览、`0` 重置缩放、`Esc` 优先重置缩放再清除分类筛选。
  - 严禁调用 `getModifierKeyState('Meta')`（会抛 401），Meta 键统一检查 `event.metaKey !== 0`。

### 5.3 右侧可折叠详情栏：`components/TreemapInspector.ets`
- 宽度 `272vp`（带平滑展开/收起过渡），顶栏右侧提供切换图标按钮。
- 内容：选中节点名称/完整路径、大号体积/文件数、**多色类型构成条（Mix Bar）**、2×2 统计卡（占当前视图比例、文件数、主要类型、节点类型）、快捷按钮（下钻/打开目录 或 打开文件/复制路径）、**Top 子项排行列表**（悬停某项时设置 `hoveredId`，反向点亮画布对应方块；双击下钻或打开）。
- **校准中提示**：当 `calibrating === true` 时，在工具条或详情栏顶部展示轻量提示条「正在后台统计文件大小，分布将自动更新」，并提供一键切换「按文件数」预览。

---

## 6. 分阶段实施计划（Milestones）

> **协作规则**：每完成一个 Milestone，须自检通过并汇报改动清单与测试输出，**经审核方确认后再进入下一阶段**。

| 阶段 | 核心交付物 | 必须通过的验证 |
| :--- | :--- | :--- |
| **M1：Rust 核心与 N-API** | `native/src/treemap.rs`、`engine.rs` 缓存接入、`napi_api.rs` 导出、`index.d.ts`、`SearchEngineBridge.ets` | `cargo test` 全通过（含 Squarified 面积守恒、Others 合并、零值安全、多根目录、缓存失效单测）；使用 `ohrs build --release` 编译并更新 `entry/libs/{arm64-v8a,x86_64}/libfilesearch.so` |
| **M2：ArkTS 领域层与 VM** | `domain/TreemapViewport.ets`、`viewmodel/TreemapViewModel.ets`、`tools/domain-guard/cases/treemapviewport.test.ts` | `node tools/domain-guard/run.mjs` 全部通过（覆盖 `zoomAt` 不动点、`clampView`、`hitTest`、面包屑、过滤匹配） |
| **M3：基础 UI 与 Canvas 静态渲染** | `Index.ets` 模式切换、`SearchSidebar.ets` 联动与左下角键位卡、`TreemapCanvas.ets` 静态分层材质绘制、`TreemapInspector.ets` 可折叠详情栏、右键菜单复用 | Release DevEco Studio 执行 `hvigorw.bat assembleHap --mode module -p product=default --no-daemon` 编译 0 Error、0 新增 Warning；深浅色主题均正常 |
| **M4：动效、滚轮穿层与体验打磨** | 下钻/返回缩放动效、指标/深度形变动效、悬停聚光灯与光标扫光、`onAxisEvent` 滚轮连续缩放穿层、Top 子项双向联动、2in1 快捷键与校准自动刷新 | `cargo test` + `domain-guard` + `hvigorw assembleHap` 全绿；人工按第 8 节清单逐项实测 |

---

## 7. 工程约束与避坑清单（Guardrails）

1. **构建环境（必须使用 Release SDK）**：
   - `DEVECO_SDK_HOME="D:\Program Files\Huawei\DevEco Studio\sdk"`
   - `OHOS_NDK_HOME="D:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony"`
   - `PATH` 前置 `D:\Program Files\Huawei\DevEco Studio\jbr\bin`
   - 严禁切换回 Beta SDK，确保产物 `pack.info` 中 `releaseType` 为 `"Release"`。
2. **双架构 `.so` 同步**：修改 Rust 代码后必须同时构建并复制 `arm64-v8a`（真机）与 `x86_64`（模拟器）两份 `libfilesearch.so`。
3. **静止零耗电**：Canvas 动画循环仅在 `anim !== null`、相机未收敛、或悬停光强未收敛时请求下一帧；静止画面必须停止定时/帧回调。
4. **严禁污染仓库**：不得提交签名文件、`.p12/.cer/.p7b`、`.cache/`、`entry/oh-package-lock.json5`，以及本地私有文档（`docs/HARMONY-RUST-PLAYBOOK.md`、`docs/RUST-GUI-ARCHITECTURE-GUIDE.md`）。

---

## 8. 审核与验收清单（Review Checklist）

- [ ] **算法正确性**：任意目录下所有瓦片（含 `Others`）总面积严格落在视口内、无重叠、无 `NaN`/负宽高；空目录、单文件目录、全 0 字节目录均不崩溃。
- [ ] **性能指标**：10 万级索引下 `computeTreemap` 命中缓存耗时 < 5ms；Canvas 静止态 CPU 占用 0%；拖动窗口/切换指标流畅无卡顿。
- [ ] **视觉一致性**：6 大文件类型色板与 `FileKindIcon.ets` 完全一致；浅色与深色模式文字对比度清晰；父目录容器与叶子块层次分明。
- [ ] **滚轮穿层手感**：向上滚轮时鼠标所指目录保持在光标下方不漂移；超过阈值顺滑进入且不连跳两层；缩小到 `1.0×` 继续下滚顺滑退回父目录。
- [ ] **快捷键合规**：输入框内 `Ctrl+A/C/V/X` 与系统快捷键完全不受影响；列表与空间视图 `Space`/`Enter`/`Backspace`/`Esc` 行为一致且不触发 `401` 异常。
- [ ] **隐私与日志**：新增 Rust/ArkTS 代码无任何路径/文件名日志输出。
- [ ] **版权合规**：`native/src/treemap.rs` 文件头保留对 `disktree`（MIT License）的清晰致谢说明。
