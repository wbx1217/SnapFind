# 闪搜 · SnapFind

面向 **HarmonyOS PC（2in1，兼容 HarmonyOS 6.0.0(20)+）** 的极速本地文件搜索工具：底层采用 **Rust N-API** 紧凑内存索引与流式 Top-K 引擎，上层基于 **ArkTS / ArkUI 状态管理 V2** 打造轻盈三栏桌面工作台，支持毫秒级多词检索、实时预览、全键盘操作与系统级分享联动。

---

## 核心特性

### 极速 Rust 检索引擎（`native/`）
- **紧凑 Arena 内存模型**：16B `CompactEntry` + 双字节池（`lower_arena` / `orig_arena`）+ CSR 目录索引；20 万级条目（含去重名池、`char_mask` 与拼音索引）堆内存控制在 **≤ 21 MB**（旧版约 16 MB，Rust 测试断言上界），搜索时仅需一次 `Arc::clone`。
- **两阶段扫描 + 无锁校准**：
  1. 阶段一仅遍历命名空间并原子发布不可变 `IndexStore`，索引瞬间可搜；
  2. 阶段二后台按目录 `fstatat` 异步校准文件大小与修改时间，并支持视口级按需水合（`hydratePaths`）；元数据格采用 16B `seqlock`（`size`/`mtime` + 单字原子状态位），保证无撕裂读且 `verified`/`failed` 严格互斥。
  - **二进制快照秒开**：V4 只读索引 `mmap`（`index.v4.*.ro`）+ 元数据侧车（`index.v4.meta`）+ 原子清单，应用退后台同步落盘（`flushSnapshot`），冷启动直接恢复上次索引；托盘闲置时按需 `trimMemory()` 回收干净页。
- **多词 AND + 流式有界 Top-K**：支持空格分词多关键词、全部命中高亮合并（UTF-16 码元精准对齐中文/Emoji）、分类位掩码、后缀白名单及按名称/修改时间/大小升降序排序。

### HarmonyOS PC 桌面交互体验（`entry/`）
- **三栏自适应工作台**：左侧智能分类与索引目录边栏 + 中间虚拟滚动（`Repeat.virtualScroll()`）结果列表 + 右侧快速详情与操作面板。
- **一次授权、精细范围控制**：通过系统 `DocumentViewPicker` 结合 `ohos.permission.FILE_ACCESS_PERSIST` 持久化授权（优先读写，失败降级只读）；右侧抽屉 `DirectoryScopeSheet` 支持任意层级目录懒加载三态勾选（含「全选挖洞」排除子目录）与可开关排除规则；可随时在抽屉内「撤销目录授权」（二次确认后对 RW/RO 两条系统持久化授权调用撤销并核实，确认后清空本地授权记录、索引范围与引擎结果，之后可重新授权；系统撤销未确认时保留原授权/范围并提示重试，本地记录清理失败时会清空内存授权/范围并明确警告）；主工作台在只读授权下执行删除失败会提示并引导重新授权写权限（全局快搜遇到只读授权仅提示「缺少写入权限」、不自动拉起 Picker，需回到主工作台重新授权）；授权失效区分「已撤销/失效」（清陈旧记录并引导重新授权）与「瞬时 IPC 错误」（保留授权并可重试）；全局排除名单按 ASCII 忽略大小写，与引擎剪枝一致。
- **完整系统能力集成**：支持系统默认应用打开、文件管理器定位、系统 QuickLook 快速预览、路径复制、复制文件/多选批量复制、移入系统回收站（二次确认）、ShareKit 系统分享与面板生命周期同步的**碰一碰分享**（`harmonyShare`）。
- **全局快搜与托盘常驻**：独立悬浮窗（约 560vp 宽，零态单行 56vp，输入后渐进展开最多 7 条结果），默认热键 `Alt + Q`（被占用时依次回退 `Alt + Space` → `Ctrl + Alt + Q`，可在设置中从 5 个预设组合切换）；系统托盘常驻，关闭主窗默认隐藏到托盘（可关闭该行为）。
- **克制的视觉反馈**：顶栏一体化刷新胶囊整枚可点击，按 扫描中 / 校验中 / 扫描完成 / 扫描失败 / 未索引 N 项 等状态切换文案与色彩，完成时平滑切换至绿色打勾动效并短暂停留。

---

## 键盘快捷键

| 快捷键 | 作用域 | 功能说明 |
| --- | --- | --- |
| `Ctrl + F` | 全局 | 聚焦主搜索框并开始输入 |
| `↑` / `↓` | 主工作台 / 搜索框 | 上下切换选中搜索结果并自动滚入视口（焦点在搜索框时自动退出编辑并移交焦点） |
| `Enter` | 主工作台 / 搜索框 | 打开当前选中的文件或目录 |
| `Space` | 主工作台 | 调用系统快速预览当前选中文件 |
| `Ctrl + Shift + C` | 主工作台（搜索框聚焦时不触发） | 复制当前选中项的完整文件路径 |
| `Esc` | 全局 | 依次 关闭弹层/菜单 → 清空多选 → 清空关键词 → 清空条件胶囊 → 清空目录范围 → 退出输入框焦点 |

---

## 目录结构

```text
snapfind/
├── AppScope/                       # 应用级配置与图标资源（com.pangyou.snapfind）
├── entry/
│   ├── libs/                       # 预编译的 Rust 引擎 .so（arm64-v8a / x86_64）
│   └── src/main/
│       ├── cpp/types/libfilesearch/ # ArkTS 侧 N-API 类型声明
│       └── ets/
│           ├── common/             # 常量、主题令牌（AppTheme）、格式化与高亮工具
│           ├── components/         # 三栏组件、顶栏状态胶囊、范围抽屉等
│           ├── data/               # N-API 桥接、持久化 Store、文件/授权/热键/托盘 Service
│           ├── domain/             # 纯业务规则（选择归一化、排除策略、后缀过滤等）
│           ├── pages/              # 主工作台页面（Index.ets）
│           └── viewmodel/          # ArkUI V2 @ObservedV2 状态编排
├── native/                         # Rust N-API 检索引擎（ohos-rs）
│   ├── build-ohos.sh               # 交叉编译 arm64-v8a + x86_64 并安装到 entry/libs/
│   └── src/                        # scanner / index / query / model / snapshot / hydrate / napi_api
├── tools/
│   ├── check.sh                    # 一键运行 domain 护栏测试
│   ├── verify-all.sh / verify-all.mjs  # 全量验证门禁（Rust / domain / 契约 / HAP）
│   ├── contract-check.mjs          # N-API 静态契约检查（Rust ↔ d.ts ↔ 桥接层）
│   ├── contract-check.selftest.mjs # 契约门禁负向自测（返回类型/实参顺序/裸 #[napi] 变异）
│   └── domain-guard/               # 脱离模拟器的纯 Node.js 领域层单测（用例数见「测试」）
└── docs/                           # 术语表（GLOSSARY）、规格（SPEC-*）、功能盘点与架构决策记录（ADR-001~005）
```

---

## 环境要求与构建

### 1. 环境准备
- **DevEco Studio**（HarmonyOS SDK `26.0.0` 及以上，包含 Native SDK）
- **Rust 工具链**（`rustc >= 1.88`）与 [`ohrs`](https://ohos.rs/)（仅在修改 `native/src/` 后重编 `.so` 时需要）
- **Node.js ≥ 22.18（或 ≥ 23.6；已验证 v24.14.0）**：`domain-guard` / `verify-all.mjs` / `contract-check.mjs` 直接使用 `import.meta.dirname` 与 Node 原生 TypeScript 类型擦除（`import './x.ts'`）；Node 22.6–22.17 与 23.0–23.5 需额外加 `--experimental-strip-types`。

### 2. 直接运行 ArkTS 工程
仓库已预置编译好的 `arm64-v8a` 与 `x86_64` 引擎产物（`entry/libs/`）：
1. 使用 DevEco Studio 打开工程根目录；
2. 配置本机自动签名（不会提交到仓库，已由 `.gitignore` 忽略 `.sign/`）；
3. 连接 HarmonyOS PC 真机或 2in1 模拟器，直接点击 **Run** 即可。

### 3. 修改 Rust 引擎后重新编译 `.so`
> 注意：Hvigor 默认不会自动触发 Rust 编译。改动 `native/src/` 后需先重编 `.so`，再由 DevEco Studio / Hvigor 打包。

```bash
# 在 native/ 目录下执行（自动探测 DevEco Studio Native SDK）
cd native
bash build-ohos.sh
```

命令行打包 HAP：
```bash
hvigorw assembleHap --mode module -p product=default --no-daemon
```

全量验证门禁（依次执行 Rust 单测、`cargo check --lib` 项目零 warning、`.so` 新鲜度、`domain-guard`、N-API 契约检查及负向自测、HAP 构建与 `ohosTest` 测试目标编译）：
```bash
bash tools/verify-all.sh            # 改了 native/src/ 时追加 --native 重编两个 ABI
node tools/verify-all.mjs --native  # 等效 Node 入口（Git Bash 管道异常时使用）
```

> Windows 实测环境提示：若 `hvigorw` 报 `ENOENT ... \.hvigor\project_caches\...\@ohos\hvigor\bin\hvigor.js`，可将环境变量 `HVIGOR_USER_HOME` 指向工作区内的专用缓存目录（例如 `D:\Harmony\file-search\.tmp\hvigor-home`）后重跑 `node tools/verify-all.mjs`（Node 校验器会继承该环境变量）。本机以此方式跑通全量门禁：Rust 170 passed / 1 ignored、host 与 OHOS release 均 0 project warning、`.so` 新鲜、N-API 契约一致、domain-guard 217/217、HAP `BUILD SUCCESSFUL`。

---

## 测试

```bash
# 1. Rust 引擎单元测试（171 项：170 passed / 0 failed / 1 ignored；ignored 需真实 hmdfs 目录）
cargo test --manifest-path native/Cargo.toml

# 2. ArkTS domain 层纯逻辑护栏测试（217 个用例；含 domain 纯净性 + 种子/用例注册覆盖完整性）
node tools/domain-guard/run.mjs

# 3. N-API 静态契约检查（Rust ↔ 手写 d.ts ↔ 生成 d.ts ↔ SearchEngineBridge）
node tools/contract-check.mjs
node tools/contract-check.selftest.mjs  # 负向自测：返回类型 / 实参顺序 / 裸 #[napi] 变异必须被拒绝

# 4. 全量门禁（Rust 单测 / cargo check 零 warning / .so 新鲜度 / domain-guard / 契约 / HAP）
node tools/verify-all.mjs --native
```

> 说明：`entry/src/ohosTest/ets/test/Ability.test.ets` 由 `verify-all` 的 `ohosTest` 目标编译（防止测试与生产 API 失配），实际执行仍需 DevEco Studio / 真机测试目标；`entry/src/test/LocalUnit.test.ets` 需用 DevEco Studio 的 Local Test 手动运行。自动化断言覆盖以 Rust 单测、domain-guard（217 例）、N-API 契约及负向自测、`.so` 双 ABI 构建/新鲜度与 HAP 构建为准。

---

## 架构文档

项目关键设计决策与演进脉络均记录在 [`docs/`](docs/) 中：
- [`docs/GLOSSARY.md`](docs/GLOSSARY.md) — 核心术语与工程实现口径
- [`docs/adr/ADR-001-directory-scope-and-permission.md`](docs/adr/ADR-001-directory-scope-and-permission.md) — 单次 Picker 持久化授权策略
- [`docs/adr/ADR-002-directory-tree-and-blacklist.md`](docs/adr/ADR-002-directory-tree-and-blacklist.md) — 懒加载目录树与三态归一化
- [`docs/adr/ADR-003-default-excludes-and-conflict.md`](docs/adr/ADR-003-default-excludes-and-conflict.md) — 默认排除名单与冲突规则
- [`docs/adr/ADR-004-navigation-hds-and-v2.md`](docs/adr/ADR-004-navigation-hds-and-v2.md) — ArkUI V2 状态管理规范
- [`docs/adr/ADR-005-result-identity-and-incremental-updates.md`](docs/adr/ADR-005-result-identity-and-incremental-updates.md) — 结果身份、Repeat 复用与两阶段扫描引擎

---

## 版权与许可

`Copyright (c) 2026 wbx. All Rights Reserved.`

本项目当前处于早期打磨阶段，**暂未开放开源协议与二次开发授权**，仅供浏览、学习与交流。未经作者明确许可，请勿复制、修改、二次开发或重新分发本仓库代码及构建产物；后续版本稳定后将正式开放开源许可。
