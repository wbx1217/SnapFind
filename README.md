# 闪搜 · SnapFind

面向 **HarmonyOS PC（2in1，兼容 HarmonyOS 6.0.0(20)+）** 的极速本地文件搜索工具：底层采用 **Rust N-API** 紧凑内存索引与流式 Top-K 引擎，上层基于 **ArkTS / ArkUI 状态管理 V2** 打造轻盈三栏桌面工作台，支持毫秒级多词检索、实时预览、全键盘操作与系统级分享联动。

---

## 核心特性

### 极速 Rust 检索引擎（`native/`）
- **紧凑 Arena 内存模型**：16B `CompactEntry` + 双字节池（`lower_arena` / `orig_arena`）+ CSR 目录索引，20 万级条目约占 16 MB 内存，搜索时仅需一次 `Arc::clone`。
- **两阶段扫描 + 无锁校准**：
  1. 阶段一仅遍历命名空间并原子发布不可变 `IndexStore`，索引瞬间可搜；
  2. 阶段二后台按目录 `fstatat` 异步校准文件大小与修改时间，并支持视口级按需水合（`hydratePaths`）；元数据格采用 24B `seqlock` + 单字原子状态位，保证无撕裂读且 `verified`/`failed` 严格互斥。
- **二进制快照秒开**：前缀压缩 + `crc32fast` 硬件加速校验，应用退后台同步落盘（`flushSnapshot`），冷启动直接恢复上次索引。
- **多词 AND + 流式有界 Top-K**：支持空格分词多关键词、全部命中高亮合并（UTF-16 码元精准对齐中文/Emoji）、分类位掩码、后缀白名单及按名称/修改时间/大小升降序排序。

### HarmonyOS PC 桌面交互体验（`entry/`）
- **三栏自适应工作台**：左侧智能分类与索引目录边栏 + 中间虚拟滚动（`Repeat.virtualScroll()`）结果列表 + 右侧快速详情与操作面板。
- **一次授权、精细范围控制**：通过系统 `DocumentViewPicker` 结合 `ohos.permission.FILE_ACCESS_PERSIST` 持久化授权；右侧抽屉 `DirectoryScopeSheet` 支持任意层级目录懒加载三态勾选（含「全选挖洞」排除子目录）与可开关排除规则。
- **完整系统能力集成**：支持系统默认应用打开、文件管理器定位、系统 QuickLook 快速预览、路径复制、ShareKit 系统分享与面板生命周期同步的**碰一碰分享**（`harmonyShare`）。
- **轻量音画反馈**：顶栏一体化刷新胶囊，扫描完成时平滑切换至绿色打勾动效并同步播放轻柔完成提示音（`SoundPool`）。

---

## 键盘快捷键

| 快捷键 | 作用域 | 功能说明 |
| --- | --- | --- |
| `Ctrl + F` | 全局 | 聚焦主搜索框并开始输入 |
| `↑` / `↓` | 主工作台 / 搜索框 | 上下切换选中搜索结果并自动滚入视口（焦点在搜索框时自动退出编辑并移交焦点） |
| `Enter` | 主工作台 / 搜索框 | 打开当前选中的文件或目录 |
| `Space` | 主工作台 | 调用系统快速预览当前选中文件 |
| `Ctrl + Shift + C` | 主工作台 / 搜索框 | 复制当前选中项的完整文件路径 |
| `Esc` | 全局 | 依次关闭范围抽屉 / 退出输入框焦点 / 清空当前搜索词 |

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
│           ├── data/               # N-API 桥接、持久化 Store、文件/授权/音效 Service
│           ├── domain/             # 纯业务规则（选择归一化、排除策略、后缀过滤等）
│           ├── pages/              # 主工作台页面（Index.ets）
│           └── viewmodel/          # ArkUI V2 @ObservedV2 状态编排
├── native/                         # Rust N-API 检索引擎（ohos-rs）
│   ├── build-ohos.sh               # 交叉编译 arm64-v8a + x86_64 并安装到 entry/libs/
│   └── src/                        # scanner / index / query / model / snapshot / hydrate / napi_api
├── tools/
│   ├── check.sh                    # 一键运行 domain 护栏测试
│   └── domain-guard/               # 脱离模拟器的纯 Node.js 领域层单测（108 用例）
└── docs/                           # 术语表（GLOSSARY）、功能盘点与架构决策记录（ADR-001~005）
```

---

## 环境要求与构建

### 1. 环境准备
- **DevEco Studio**（HarmonyOS SDK `26.0.0` 及以上，包含 Native SDK）
- **Rust 工具链**（`rustc >= 1.88`）与 [`ohrs`](https://ohos.rs/)（仅在修改 `native/src/` 后重编 `.so` 时需要）
- **Node.js 18+**（运行 `domain-guard` 纯逻辑测试）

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

---

## 测试

```bash
# 1. Rust 引擎单元测试（73 个用例）
cargo test --manifest-path native/Cargo.toml

# 2. ArkTS domain 层纯逻辑护栏测试（108 个用例）
node tools/domain-guard/run.mjs
```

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
