# SPEC-QUICK-LAUNCHER：全局快速启动器与系统托盘常驻规格说明书

> 状态：`ready-for-agent`  
> 目标形态：HarmonyOS PC / 2in1（API 20+ / Target API 26，纯 ArkUI V2 + Rust N-API）  
> 设计基准：Apple Spotlight / Raycast / Listary 成熟交互范式 + 鸿蒙原生通透毛玻璃质感  

---

## Problem Statement

当前「闪搜」仅提供完整的三栏主工作台（侧边栏 + 高密度文件列表 / 空间分布 + 详情栏）。当用户正在写文档、看代码或浏览网页，只想用 2 秒钟找到一个文件并直接打开时，必须切回完整主窗口，打断当前桌面上下文；且用户点主窗口右上角关闭按钮会直接退出进程，下次再找文件不得不重新冷启动，无法做到「随叫随到、用完即走」。

---

## Solution

在现有三栏主工作台之外，新增一套 **Global Quick Launcher（全局快速启动器）与 Tray-Resident Lifecycle（系统托盘常驻）**：

- **后台常驻不打扰**：主窗口关闭时默认隐藏至 PC 系统状态栏（托盘），保持 Rust 百万级内存索引常驻；状态栏图标采用 24vp 纯白/纯黑极简线框双色适配，左键呼出主工作台，右键提供精简 3 项菜单（快速搜索、打开主窗口、重新扫描），退出直接复用系统原生项。
- **全局热键秒级唤起**：无论用户当前在哪个应用，按下全局热键（默认优先 `Alt + Space`，冲突自动降级 `Alt + Q` → `Ctrl + Alt + Q`，支持用户在偏好设置中一键录制自定义热键），立即在屏幕上方居中弹出无边框、圆角、通透毛玻璃的**单行极简搜索条**，且绝不激活后台隐藏的主窗口。
- **渐进式动态展开**：零态只是一条干干净净的单行搜索框（不展示热键徽标、不展示冗余历史列表）；输入文字后才以流畅动效向下展开单列紧凑结果（最多 7 条）与一行极简类型快筛；若无精确结果自动回退「相似结果」，两者皆空时展示简洁空态文案。
- **纯键盘闭环与无损移交**：焦点始终留在输入框（Combobox 语义），`↑ / ↓` 移动游标，`Enter` 打开并收起，`Space` 系统快速预览，`Ctrl+C` 复制文件、`Ctrl+Shift+C` 复制路径、`Ctrl+K` / 右键展开次级动作菜单，`Ctrl+Enter` 或点击底部入口把当前搜索词与筛选条件**无损移交**给完整主工作台；点击外部或按 `Esc` 轻触收起（Light Dismiss），10 秒内临时再唤起自动保留并全选上次输入，超过 10 秒或已执行打开动作则回归干净零态。

---

## User Stories

### 系统托盘与常驻生命周期
1. 作为高频桌面用户，我希望在启动闪搜后右上角系统状态栏自动出现极简纯白/纯黑自适应线框图标，以便随时感知索引已在后台待命。
2. 作为桌面用户，我希望点击主窗口右上角「×」时默认将主窗口彻底隐藏至状态栏托盘（不占任务栏/Dock 活跃窗口位）而非直接退出，以便内存索引保持常驻。
3. 作为桌面用户，我希望左键点击状态栏托盘图标时立即显示并置顶主工作台，以便快速进入完整视图或空间分布。
4. 作为桌面用户，我希望右键点击状态栏托盘图标时看到精简 3 项菜单（「快速搜索（显示当前热键）」「打开主窗口」「重新扫描」），且不与系统自带「退出」项重复，以便界面清爽一致。
5. 作为桌面用户，我希望在偏好设置中可以关闭「关闭主窗隐藏到托盘」开关，以便按个人习惯决定点击「×」是隐藏还是直接退出。
6. 作为桌面用户，我希望通过托盘系统「退出」彻底结束应用时，系统安全落盘内存快照、注销全局热键并移除托盘图标，不残留幽灵图标。

### 全局热键与零闪烁唤起
7. 作为多任务桌面用户，我希望在任意其他应用或桌面环境下按下全局热键就能立刻唤起快速搜索窗，而不必先切换回闪搜主窗口。
8. 作为新用户，我希望应用启动时自动检测系统已占热键，优先注册 `Alt + Space`，若被系统占用则自动平滑降级为 `Alt + Q`（再降级 `Ctrl + Alt + Q`），避免静默失效。
9. 作为桌面用户，我希望在快速搜索窗打开状态下再次按下全局热键时将其收起，形成顺手的开关切换手感。
10. 作为桌面用户，我希望唤起快速搜索窗时后台隐藏的主工作台绝不会被顺带拉到前台，保持当前工作流不被打断。
11. 作为桌面用户，我希望每次唤起快速搜索窗都以无边框圆角毛玻璃形态瞬时出现，绝不先闪出大尺寸默认启动页和居中应用图标再缩小（彻底消除 PoC 阶段暴露的关闭重建闪烁）。
12. 作为高阶用户，我希望在主窗口右上角的偏好设置弹窗中一键录制自定义全局热键，并实时获得冲突检测与错误提示，以便按个人肌肉记忆定制快捷键。

### 零态、动态展开与视觉质感
13. 作为追求极简的桌面用户，我希望刚唤起且尚未输入文字时，屏幕中央只显示一条紧凑的单行毛玻璃搜索框，不显示热键提示徽标，也不主动堆砌杂乱的推荐列表。
14. 作为桌面用户，我希望在开始打字后，下方结果区通过流畅动效平滑展开，且窗口高度随结果条数动态适配，不留大片空白也不遮挡下方桌面点击。
15. 作为桌面用户，我希望结果列表采用单列紧凑范式（宽约 640vp，最多 7 条），每行清晰呈现文件类型图标、命中高亮文件名、弱化父目录路径与右侧极简元信息（大小/时间），一眼扫清目标。
16. 作为桌面用户，我希望在输入关键词但精确命中为 0 时，引擎自动回退展示「相似结果」并给出克制的分隔提示，避免拼错一两个字就扑空。
17. 作为桌面用户，我希望当精确结果与相似结果均为空时，只呈现一句简洁优雅的「未找到匹配文件」空态文案，而非一整块冰冷空白。
18. 作为视觉敏感型用户，我希望快速搜索窗在浅色与深色系统模式下均呈现鸿蒙原生通透毛玻璃质感与苹果克制配色，选中行采用中性玻璃高光而非生硬纯色蓝块。

### 渐进式筛选与输入法体验
19. 作为桌面用户，我希望零态时完全不展示筛选按钮，只在输入文字展开结果后才在列表上方浮现一行极简类型快筛（全部 / 文档 / 图片 / 文件夹），降低心智负担。
20. 作为效率用户，我希望快速搜索框直接复用现有 `QueryTokens` 语法，敲空格自动把 `ext:pdf`、`*.png`、`dm:7d`、`size:>10mb`、`folder:` 等转为简洁胶囊，同时支持全拼、首字母、多音字与中文全角冒号。
21. 作为中文用户，我希望在使用中文输入法组字期间，敲空格选词、按 `Enter` 上屏英文或按 `Esc` 取消候选窗时，绝不误触发打开文件、提取半截胶囊或关闭快速搜索窗。

### 键盘优先闭环、次级动作与主窗交接
22. 作为键盘流用户，我希望焦点始终停留在输入框内，按 `↑ / ↓` 移动下方高亮游标的同时仍可随时继续补字或退格，无需在输入框与列表间来回切换焦点。
23. 作为键盘流用户，我希望按下 `Enter` 立即打开高亮文件并收起快速搜索窗，记录常用度加权（Frecency），让常用文件越搜越靠前。
24. 作为键盘流用户，我希望按下 `Space`（输入框无待输入空格或通过快捷方式）能调用系统快速预览（PreviewKit）查看文件内容，无需启动重型外部软件。
25. 作为键盘流用户，我希望在快速搜索窗内直接按 `Ctrl+C` 复制选中文件、按 `Ctrl+Shift+C` 复制文件路径，并获得轻盈反馈。
26. 作为用户，我希望按 `Ctrl+K` 或右键点击某条结果时弹出精简次级动作菜单（打开、快速预览、复制、打开所在目录、复制路径、复制文件名、移入回收站），且菜单展开期间不触发失焦收起。
27. 作为用户，我希望在浮窗内删除文件（移入回收站）后，索引与主窗口列表同步移除该项，两边状态严格一致。
28. 作为用户，当命中数量超过 7 条或需要空间分析/高级筛选时，我希望按 `Ctrl+Enter` 或点击底部「在主窗口查看全部 N 项」，将当前关键词、已提取胶囊与类型筛选无损移交至完整三栏主工作台，同时收起浮窗。

### 轻触收起与智能记忆
29. 作为桌面用户，我希望点击快速搜索窗外任意桌面区域或按下 `Esc` 时，浮窗立即轻触收起（Light Dismiss）并将焦点干净归还给原先正在使用的应用。
30. 作为桌面用户，我希望若因误点外部或按 `Esc` 临时收起且在 10 秒内再次按热键唤起，输入框保留上次内容并全选高亮（直接打字即覆盖，按方向键可继续选）；若超过 10 秒或上次已回车打开文件，则自动清空回到干净零态单行框。
31. 作为桌面用户，我希望当输入框内有文字或胶囊时，按 `Esc` 遵循清晰的分层语义：有次级菜单先关菜单 → 否则直接收起浮窗（保持极速退出直觉）。

---

## Implementation Decisions

### 1. 严格分层架构与模块职责（禁止单文件堆砌，最大化复用）

整个特性严格遵循本工程五层架构（`domain` → `data` → `viewmodel` → `components` → `pages / ability`），并遵守 `domain-guard` 护栏与全量 ArkUI V2 约束：

- **Domain 纯逻辑层（零 `@kit.*` / `@ohos.*` 依赖，可独立单测）**
  - **复用现有模块**：`QueryTokens`（胶囊解析、全角冒号、窄宽折叠、Backspace 弹出）、`SearchSeqGate`（并发防乱序与分块取消）、`SimilarListModel`（精确/相似结果切换语义）。
  - **新增 `QuickLauncherPolicy`**：负责全局热键候选序列生成、系统热键冲突比对、组合键可读标签格式化（如 `Alt + Space` / `Alt + Q`）、以及录制热键合法性校验（强制 1~4 修饰键 + 1 非修饰主键，符合鸿蒙 `HotkeyOptions` 约束）。
  - **新增 `QuickSessionState`**：负责快速搜索会话纯状态机——包含 10 秒智能记忆窗口判定（临时收起保留全选 vs 超时/已执行清空）、动态窗口高度计算（零态单行 / 空态 / N 条结果精确 vp 高度映射）、Light Dismiss 抑制计数（动作菜单或删除确认弹窗期间暂停失焦收起）、以及主窗交接载荷（`HandoffPayload`）构建。

- **Data 持久化与系统服务层（细粒度拆分，单模块单职责）**
  - **复用现有模块**：`SearchRepository`（共享同一进程内 Rust N-API 索引单例与 `searchAsync` / `hydratePaths` / `removeIndexedPath`）、`FileActionService`（打开、系统快速预览、复制文件、复制路径、打开所在目录、移入回收站）。
  - **新增 `LauncherPrefsStore`**：基于 Preferences 持久化用户偏好——自定义全局热键编码、`closeToTray` 开关（默认 `true`），提供读写与默认值兜底。
  - **拆分系统协调服务（原 PoC 的单体服务拆为三个高内聚协作模块）**：
    - `GlobalHotkeyService`：封装 `@kit.InputKit` 的 `getAllSystemHotkeys`、`on('hotkeyChange')`、`off('hotkeyChange')`，支持运行时动态换绑热键并返回明确冲突错误码（`4200002` / `4200003`）。
    - `StatusBarTrayService`：封装 `@kit.StatusBarExtensionKit` 的 `statusBarManager`，负责加载 24vp 纯白/纯黑极简放大镜线框 `PixelMap`、维护精简 3 项右键菜单（快速搜索动态同步热键文案 / 打开主窗口 / 重新扫描）、处理左键打开主窗、并在应用退出时清理图标。
    - `QuickLauncherCoordinator`：作为高层编排协调器，统一管理双 `UIAbility`（主窗与快速搜索窗）的 `hideAbility` / `showAbility` 生命周期、防销毁拦截、以及从快速搜索窗向主工作台的 `HandoffPayload` 事件传递。

- **ViewModel 层（纯 `@ObservedV2` + `@Trace`）**
  - **新增 `QuickSearchViewModel`**：管理快速搜索页的全部响应式状态（`query`、`tokens`、`typeMask`、`hits`、`isSimilarFallback`、`totalMatched`、`selectedIndex`、`imeComposing`、`actionMenuOpen`），复用 `SearchRepository.searchAsync`（`limit = 7`）与 `SearchSeqGate`；对外暴露语义化方法（`onInputChange`、`selectScope`、`moveSelection`、`executePrimary`、`handoffToMain`、`onWindowShow`、`onWindowHide`）。
  - **扩展 `SearchViewModel`（主工作台）**：增加 `applyHandoff(payload)` 方法，接收来自快速搜索窗的关键词、胶囊与类型筛选，同步刷新主列表并聚焦主搜索框；响应托盘「重新扫描」触发事件。

- **Components 可复用 UI 组件层（纯 `@ComponentV2`）**
  - **复用现有工具与样式**：`AppTheme`（语义色/圆角/字号）、`FileKindIcon`（文件类型图标映射）、`HighlightSegments`（文件名命中高亮切分）。
  - **新增 `QuickResultRow`**：单列紧凑结果行组件（类型图标 + 高亮文件名 + 弱化父目录 + 右侧元信息 + 中性玻璃选中态 + 鼠标悬停同步游标 + 右键上下文菜单锚点）。
  - **新增 `QuickActionMenu`**：复刻并共享主工作台动作清单的轻量动作面板/菜单（支持 `Ctrl+K` 键盘选择与右键弹出）。
  - **新增 `LauncherSettingsSheet`**：主窗口右上角入口打开的极简偏好弹窗（V2 组件），包含：全局热键一键录制器（按下组合键实时预览 + 冲突校验 + 恢复默认）与「关闭主窗隐藏到托盘」开关。

- **Pages & Ability 壳层（保持极薄，只做生命周期与布局拼装）**
  - `QuickSearchAbility`：独立单例 `UIAbility`（`excludeFromMissions: true`），权限仅使用 `normal` 级别的 `ohos.permission.WINDOW_TOPMOST`（零 ACL 审核风险）。配置无边框、圆角、透明底、置顶、屏幕上方居中；**拦截 `windowWillClose` 改走 `hideAbility()` 永不销毁**；监听 `WINDOW_ACTIVE` / `WINDOW_INACTIVE` 驱动 `QuickSessionState` 轻触收起。
  - `QuickSearch` 页面：仅拼装单行输入条 + 渐进显露的快筛行 + `QuickResultRow` 列表 + 底部移交提示条；通过动效平滑衔接零态与展开态高度，并同步驱动窗口 `resize()` 以确保零态下方绝不拦截桌面点击。
  - `EntryAbility`：接入 `QuickLauncherCoordinator`、`windowWillClose` 根据 `closeToTray` 开关决定 `hideAbility()` 或正常退出；`onDestroy` 统一落盘快照并释放热键与托盘图标。

### 2. 来自 PoC 验证的关键技术契约与状态机

> 以下契约直接提炼自本机 HarmonyOS PC API 20/26 PoC 实测结论，避免实现阶段踩坑：

- **零闪烁生命周期契约**：
  - 绝不使用 `TYPE_FLOAT`（规避 `SYSTEM_FLOAT_WINDOW` 受限 ACL）。
  - `QuickSearchAbility` 一旦创建，任何关闭请求（`windowWillClose`、`Esc`、失焦、执行打开）一律只执行 `hideAbility()` 而非销毁；应用启动初始化完成主窗加载后可按需静默预热或首次唤起即常驻隐藏，确保后续每次热键唤起均为 `showAbility()` 瞬时显现，零启动页闪烁。
- **会话记忆与动态高度状态机（来自 PoC 经验提炼）**：
  ```ts
  // 会话收起原因决定 10 秒内再次唤起的行为
  type DismissReason = 'light_dismiss' | 'escape' | 'hotkey_toggle' | 'executed' | 'handoff';

  // 浮窗视觉阶段（直接驱动窗口目标高度与展开动效）
  type QuickVisualPhase =
    | 'zero'        // 空查询且无胶囊：仅单行搜索容器（~60vp）
    | 'empty'       // 有输入但精确+相似皆 0：搜索框 + 快筛行 + 简洁空态（~168vp）
    | 'results';    // 1..7 条结果：搜索框 + 快筛行 + N 行列表 + 底部移交栏（动态精确高度）
  ```
- **Light Dismiss 门禁契约**：
  - 当 `actionMenuOpen === true`、`previewing === true` 或删除确认弹窗打开时，`dismissHoldCount > 0`，此时收到的 `WINDOW_INACTIVE` 忽略不收起；弹窗关闭后计数归零并恢复输入框焦点。
- **中文 IME 护栏**：
  - 输入框接入 `onWillInsert` / 组字态跟踪，确保组字期间 `Enter` / `Esc` / 空格不穿透触发动作或胶囊误提取。
- **托盘图标资源**：
  - 在应用资源中新增两张 24vp 基准（48×48px @2x）纯白与纯黑极简放大镜线框 PNG/SVG，分别供 `StatusBarIcon.white` 与 `StatusBarIcon.black` 使用，系统按状态栏浅/深壁纸自动切换。

### 3. 分段实施与强制评审流程（Milestones & Review Gates）

严格按以下 4 个里程碑推进，**每完成一个里程碑必须执行「双视角 Code Review（Standards + Spec）→ 全部修复 → `verify-all.sh` 全绿」后才能进入下一段**；全部 4 段完成后再执行一次**全局终审（Full Architecture & UX Review）**：

- **M1：纯逻辑 Domain 层 + 持久化偏好层 + 单元测试**
  - 完成 `QuickLauncherPolicy`、`QuickSessionState`、`LauncherPrefsStore` 及全量 Node 单元测试。
  - **M1 评审门禁**：检查 `domain-guard` 纯净度、边界条件（10 秒临界点、全角冒号、修饰键合法性、抑制计数不泄漏）、`verify-all.sh` 通过。
- **M2：系统服务拆分 + 托盘图标重构 + 零闪烁窗口生命周期**
  - 将 PoC 单体服务拆分为 `GlobalHotkeyService`、`StatusBarTrayService`、`QuickLauncherCoordinator`；替换 24vp 纯白/纯黑托盘线框图标与 3 项右键菜单；修复 `QuickSearchAbility` 的 `windowWillClose` 零闪烁隐藏与动态 `resize()`。
  - **M2 评审门禁**：检查资源/监听器注销对称性、无循环依赖、无 ACL 权限、错误码兜底、`verify-all.sh` 通过。
- **M3：QuickSearch ViewModel + 极简毛玻璃 UI + 键盘闭环与主窗交接**
  - 完成 `QuickSearchViewModel`、`QuickResultRow`、`QuickActionMenu`、`QuickSearch` 页面（零态单行 → 动效展开 → 渐进快筛 → 相似兜底 → `Enter/Space/Ctrl+C/Ctrl+Shift+C/Ctrl+K/Ctrl+Enter` → 主窗 `applyHandoff` 无损交接）。
  - **M3 评审门禁**：严格审查纯 ArkUI V2 规范、Combobox 焦点与 IME 保护、Light Dismiss 与菜单互斥、无视觉割裂与文案简洁度、`verify-all.sh` 通过。
- **M4：主窗偏好设置弹窗（热键录制器 + 托盘开关）+ 全局终审**
  - 完成 `LauncherSettingsSheet` 并接入主工作台右上角入口；联调运行时动态换绑热键与 `closeToTray` 开关。
  - **全局终审（Final Review）**：跨全部 4 个里程碑做一次端到端架构、内存/监听器防泄漏、UX 细节与规范总复核，全量通过 `verify-all.sh` 后交付实机/模拟器验收。

---

## Testing Decisions

### 什么是好测试
- **只测外部行为与业务不变量，不测内部私有实现**：验证输入状态与事件序列后输出的目标高度、会话是否清空、热键是否冲突降级、移交载荷是否保真，而不绑定私有字段或 UI 节点树细节。
- **优先复用现有最高接缝**：本项目已建立纯 TypeScript `domain/` 测试套件（由 `verify-all.sh` 第 3 关自动执行，零设备依赖、毫秒级反馈），所有新业务规则全部下沉到 `domain/` 在同一接缝上验收。

### 待测模块与核心覆盖面
1. **`QuickLauncherPolicy`（新增纯 TS 单测）**
   - 默认热键候选回退顺序：`Alt + Space` 被系统占用 → 选 `Alt + Q` → 再被占用 → 选 `Ctrl + Alt + Q` → 全占则返回明确失败态。
   - 自定义热键录制校验：拒绝无修饰键、拒绝仅修饰键（如单独 `Ctrl`）、拒绝重复修饰键，接受标准组合键并生成规范显示文案与持久化编解码往返一致。
2. **`QuickSessionState`（新增纯 TS 单测）**
   - 10 秒智能记忆：`light_dismiss` / `escape` 在 9.9s 内唤起 → 保留原 query 且 `selectAll = true`；在 10.1s 后唤起 → 清空回归 `zero` 态；`executed` / `handoff` 无论间隔多久 → 下次唤起必清空回归 `zero` 态。
   - 动态阶段与窗口高度映射：`zero`（无词无胶囊）→ 单行高度；`empty`（有词无结果）→ 紧凑空态高度；`results`（1~7 条）→ 随条数线性精确递增且封顶 7 条。
   - Light Dismiss 门禁：`hold()` 后 `shouldDismissOnBlur()` 为 `false`；配对 `release()` 后恢复 `true`；多余 `release()` 不会跌破 0。
   - 主窗移交载荷：完整保留 raw query、tokens 与 typeMask。
3. **现有回归门禁（`verify-all.sh` 全 4 关）**
   - `[1/4]` Rust 123 项单测；`[2/4]` `cargo check` + `domain-guard`；`[3/4]` TS 全部单测（原 149 项 + 新增用例）；`[4/4]` `hvigorw assembleHap` 零错误零新增告警。

### 既有测试先例
- 参照本工程 `domain/` 中 `QueryTokens`、`SimilarListModel`、`SearchSeqGate`、`TreemapViewport` 的纯 TS 行为测试风格编写。

---

## Out of Scope

以下能力明确不纳入本次迭代，保持快速搜索窗极致聚焦与低心智负担：
- **系统文件对话框快切（Listary Quick Switch）**：鸿蒙 PC 沙盒机制不允许三方应用注入监听其他应用的「打开 / 保存」系统文件框。
- **通用应用启动器 / 计算器 / 网页搜索插件体系**：本期专注本地文件极速检索，不做插件生态或非文件检索。
- **快速搜索窗内嵌空间分布（Treemap）或常驻右侧详情栏**：重度分析与预览能力统一通过 `Ctrl+Enter` 移交至主工作台或 `Space` 调起系统 PreviewKit。
- **开机自启系统级配置**：本期不强绑定未验证的系统开机自启权限，待后续版本单独评估。
- **自定义窗口标题栏或 `TYPE_FLOAT` 系统悬浮窗**：坚持 `WINDOW_TOPMOST` 合规路径，不引入 ACL 审核风险。

---

## Further Notes

- **当前工作区 PoC 衔接策略**：M1~M2 将直接基于当前已验证通过的 PoC 代码进行重构拆分与升级，不浪费已有成果，最终把 PoC 临时代码全部替换为符合本 Spec 的正式分层实现。
- **多屏定位策略**：唤起快速搜索窗时按当前活跃显示器宽度居中、纵向约 20% 处定位，适配外接显示器与不同缩放比（DPI）。
- **设计一致性**：所有新增弹窗、行高亮、分割线与文案均遵循本工程既定规范——无冗余括号、单行克制、删除动作使用克制红 `AppColor.danger`、全程严守 ArkUI V2。
