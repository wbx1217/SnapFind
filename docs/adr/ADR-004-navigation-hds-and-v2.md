# ADR-004：路由迁到 Navigation（Hds）+ 状态管理统一 V2

- 状态：部分演进（2026-12-06：**导航容器部分已被右侧滑出抽屉 `DirectoryScopeSheet` 取代**；V2 状态管理规范继续生效）
- 日期：2026-12-05
- 关联：ADR-001（目录授权）、ADR-002（目录树）

## 背景

原实现用 `@ohos.router`（`router.pushUrl` / `router.back`）做页面跳转，状态层是 V1（`@Observed` + `@State` + `@ObjectLink`）。在 API 26 上遇到三个问题：

1. **`router` 已不是推荐方案**。官方推荐应用内导航统一走 Navigation + NavPathStack + NavDestination；`router` 在平板/2in1 上不支持分栏，返回拦截能力也弱。
2. **返回刷新依赖页面生命周期**。`Index.onPageShow` 在 `router` 下能拿到"从目录页返回"的时机；迁到 Navigation 后首页始终是栈底，出栈不会触发 `onPageShow`，刷新时机需要重新设计。
3. **V1/V2 混用的隐患**。Hds 系列组件基于 `@ComponentV2`，同一工程里混用两套装饰器时，状态传递边界容易出错（`@ObjectLink` 只能配 `@Observed`，在 V2 组件里不可用）。

## 决策

### 1. 导航容器用 UI Design Kit 的 HdsNavigation / HdsNavDestination

- 根容器 `HdsNavigation(pageStack)`，子页根节点 `HdsNavDestination()`，起始版本均为 5.1.0(18)。
- 标题栏继续自绘，因此二者都设 `hideTitleBar(true)`。换成系统标题栏（含随内容滚动的动态模糊）是后续独立改动，需要把按钮迁到 `titleBar.content.menu`，会改变现有交互位置，不在本次范围。
- 页面注册走**系统路由表** `resources/base/profile/router_map.json`，`module.json5` 配 `"routerMap": "$profile:router_map"`，`main_pages.json` 只保留首页。跳转用 `pushPathByName`，页面用 `@Builder export function XxxBuilder()` 暴露。

### 2. 根容器固定 `NavigationMode.Stack`

2in1 宽屏下 `Auto` 会走分栏，把首页压进默认 `navBarWidth` 的窄栏里，实测标题栏第二个按钮直接被裁掉、布局树里也查不到。目录页自身已是左右分栏，再套一层分栏更挤，因此显式固定单栏。将来若要做双栏，应同时调整 `navBarWidth` 与目录页内部布局。

### 3. 刷新时机改用显式回调，不用 `pushPathByName` 的 `onPop`

实测 `pushPathByName(name, param, onPop)` 的 `onPop` 在 HdsNavigation 出栈时不回调，首页收不到刷新信号（日志停在 `pushed`，没有任何 `scan config` 输出）。改为 V2 的 `@Provider('onDirectorySaved')` / `@Consumer` 传递回调：

- 目录页**保存成功之后**调用回调，再由首页读配置并按需重扫；
- 语义比 `onPop` 更准：只有真正提交过才需要刷新，"返回（放弃）"和外滑返回都不触发；
- 回调在 `pop()` 之前执行，避免依赖出栈时序。

### 4. 全工程统一 V2 装饰器

| 位置 | 迁移 |
| --- | --- |
| `SearchViewModel` / `DirectoryTreeViewModel` | `@Observed` → `@ObservedV2`，UI 读取字段逐个 `@Trace` |
| `Index` / `DirectoryTreePage` | `@Component` → `@ComponentV2`，`@State` → `@Local` |
| `ResultList` / `SearchFilterBar` | `@ObjectLink` → `@Require @Param` |
| 跨层共享 | `@Provide`/`@Consume` → `@Provider`/`@Consumer` |

关键点：**`@Local` 只观察引用替换，普通类的属性变化不会驱动 UI**。ViewModel 若不加 `@ObservedV2`/`@Trace`，界面上的索引数、计数、dirty 全部不刷新，且不会报错——这是 V1 迁 V2 最容易漏的一处。

## 后果

- 页面跳转与返回都走 NavPathStack，`router` 完全移除；`@ohos.router` 相关的 deprecation 警告消失。
- `DirectoryTreePage` 不再在 `main_pages.json` 注册，改为路由表懒加载；误把它留在 `main_pages` 会导致编译错误（非 `@Entry` 页面）。
- `NavPathStack`、`PopInfo`、`NavigationMode` 是 ArkUI 的全局声明，**不能从 `@kit.ArkUI` 导入**（`10311006: not exported from Kit`）；`HdsNavigation` / `HdsNavDestination` 从 `@kit.UIDesignKit` 导入。
- `@Param` 无默认值时编译器强制要求 `@Require`（`10905327`）。
- 路由名、`router_map.json` 的 `name`、`pushPathByName` 的参数三处必须一致；不一致时运行时白屏，已在 `common/constants/Routes.ets` 收敛为常量，并在 `openDirectory` 里加了异常日志，避免"点了没反应"。

## 验证

- `bash tools/check.sh`：62 断言通过（domain 层未受装饰器影响）。
- 编译：`CompileArkTS` 通过，无新增错误；`router` 相关警告消失。
- 模拟器实测（覆盖安装，保留 Picker 授权）：
  - 首页正常，无重复标题栏；按钮位置恢复为全宽布局。
  - 点「目录」→ 日志 `directory opened, stack=1`，目录页正常渲染（树、已选范围、排除名单）。
  - 勾选 `Images` → 标题「未保存」「已选 4 个目录」实时更新（`@Trace` 生效）。
  - 点「保存并返回」→ `scan config applied (roots=4 ...)`，首页索引 26→27。
  - 取消勾选再保存 → `scan config applied (roots=3 ...)`，配置恢复。
