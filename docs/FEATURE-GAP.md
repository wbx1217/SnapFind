# 功能差距盘点（参考文档 vs 当前工程）

盘点范围：`D:\文档\笔记仓库\文件搜索` 下 6 份文档。对照对象：`fileSearch_ohos` 当前实现（**2026-12-17 复核更新**；历史版本为 2026-12-06）。结论按"取舍 / 漏项 / 进阶"三类区分，并只记录当前工作区真实状态。

> 说明：本文件曾把已实现的 `search_seq`、目录树、托盘/全局快搜、删除、拼音高亮等仍列为「未实现」；下方已按当前实现逐项改正。当前规格以 `docs/SPEC-SEARCH-V2.md`、`docs/SPEC-MMAP-INDEX-V4.md`（当前持久化/冷启动与扫描基线）、`docs/SPEC-TREEMAP-VIEW.md`、`docs/SPEC-QUICK-LAUNCHER.md` 为准；`docs/SPEC-SCAN-V3.md` 是已被 V4 取代的 Scan/Snapshot V3 历史设计（仅存档，见其顶部历史横幅）。

## 一、V1 明确砍掉的取舍（不是 bug，别误当漏项）

这些是 V1 决策时主动放弃的重型设计，当时理由是"先跑通授权→扫描→边扫边搜主闭环，不引入 rkyv/mmap/双缓冲"。文档里篇幅很大，但重新纳入属于架构升级，不是补漏。

| 文档功能 | 当前状态（2026-12-17） | 说明 |
|---|---|---|
| rkyv + mmap 缓存秒开 | **已用自研 V4 双文件只读 `mmap` 替代**（`ro_store.rs` / `snapshot.rs`） | `index.v4.<id>.ro` 只读映射 + `index.v4.meta` 元数据侧车 + `index.v4.manifest` 原子清单；打开时 O(N) 结构/UTF-8 校验，不设 CRC；旧格式自动重建（见 `SPEC-MMAP-INDEX-V4.md`） |
| arc-swap 双缓冲 + 原子替换 | **已实现**（`Arc<IndexStore>` 原子替换 + `Owned → Mapped` 热切换） | 命名空间阶段原子切换，搜索零阻塞 |
| 24B 紧凑 FileEntry + name_arena | **已实现**（16B `CompactEntry` + 双字节池 + 16B `MetaCell`） | 元数据格为 16B 而非 24B：`size: AtomicU64` + `mtime: AtomicU32` + 单字原子 `word: AtomicU32`（seqlock） |
| getResultsSlice 分页 | 未实现，一次回最多 200 条（`MAX_RESULTS=200`） | 配合流式 Top-K 与前端 20/50/100/200 展示切换（仅切片渲染）已满足桌面场景 |
| search_seq 搜索取消 | **已实现**：`searchAsync` + 全局 `SearchSeqGate` + 16K 分块 `latest_search_seq` 取消 + `within` 递增收窄 + 主窗/快搜 lane 隔离 | 主窗与快搜互不取消在途请求（P2-02）；本地清空/删除通过 `SearchSeqGate.invalidate` 推进门禁 |
| 零分配分类热路径 | **已优化**（`classify_lower` 复用已小写名 + `OnceLock` 哈希表） | 扫描热路径无额外分配 |
| 扩展名全集（csv/et/ofd/psd/arw/zst/ets...） | 部分，按 `ExtTable` 常见类型归类，未知后缀归「其他」 | 低代价，可按需补充 |
| 跳字模糊结果默认进主列表 | 主动收于「相似结果」折叠行；主结果为 0 时自动回退 | 见 `SPEC-SEARCH-V2.md` M2 |

## 二、功能实现现状（按当前实现更新）

| 功能 | 来源文档 | 当前状态 | 归属层 |
|---|---|---|---|
| 点击/双击条目打开文件 | 2.ArkUI 主界面 | **已实现**（单击预览、双击/Enter 打开、Space 快速预览、ShareKit/碰一碰分享） | data/service + components |
| Enter / ↑↓ 键盘导航 | 2.ArkUI 主界面 | **已实现**（`Ctrl+F`、`↑/↓`、`Enter`、`Space`、`Ctrl+Shift+C`、`Ctrl+K`、`Ctrl+C`、`Delete`、`Esc`；根级快捷键按焦点作用域生效） | pages/Index + viewmodel |
| 搜索结果展示修改时间 | 2.ArkUI 主界面 | **已实现**（结果行与右侧预览区均展示 size + mtime，支持视口水合；失败条目显示占位符） | components + native/hydrate |
| 底部状态栏（耗时/命中数/扫描进度） | 2.ArkUI 主界面 | 主动精简：状态与刷新收口至顶栏 `IndexStatusPill` + 列表头计数；胶囊支持 扫描中/校验中/扫描完成/扫描失败/未索引 N 项/共 N 项 等状态，整枚可点击 | components |
| 目录黑名单剪枝（node_modules/.git...） | 1.Rust 源码 + 设计文档 | **已实现**：依赖组可逐项开关 + 系统目录固定排除 + 自定义名单（ADR-003）；前后端统一按 **ASCII** 忽略大小写；自定义名单上限 1024 项 / 单项 512 UTF-8 字节，超限/根上级段名在 UI 拒绝而非静默丢弃 | native/blacklist + scanner；策略在 `domain/ExcludePolicy` |
| 自定义目录 Picker + URI 持久化 | 4.设置弹窗 | **已实现**（根授权 + `FILE_ACCESS_PERSIST`；优先 READ+WRITE，失败降级 READ；Preferences 存 uri/path/label） | data + domain |
| Preferences 持久化目录配置 | 4.设置弹窗 | **已实现**（只存 uri/path/label、勾选/排除规则、界面偏好、最近搜索、热键/托盘偏好） | data |
| 冷启动 URI 权限自动激活 | 4.设置弹窗 | **已实现**（跨重启实测有效；先激活 RW，失败回退 RO） | data/service |
| 目录树勾选任意层级子目录 | 4.设置弹窗 | **已实现**：右侧抽屉 `DirectoryScopeSheet` + 懒加载树（Rust `listSubdirs`）+ 三态勾选 + 挖洞回选 + 深层缩进封顶 / 加载失败区分错误与空目录 | data + domain + components |
| 根勾选迁移保留排除 | — | **已实现**：`RootExpansion.migrateRootInclude` 成对迁移 includes/excludes；`SelectionModel.normalize` 保留「排除祖先之下显式回选」的最深 include | domain |
| 撤销目录授权 / 写权限重新授权 | — | **已实现**：范围抽屉「撤销目录授权」二次确认后，`RootAuthService.release()` 对 RW/RO 两条策略都 `revokePermission` 并用 `checkPersistentPermission` 核实；仅确认撤销后才清空本地记录、勾选范围、引擎结果与 Treemap（`SearchViewModel.revokeAuthorization` 无论返回值都同步 UI/引擎）。**OS 撤销未确认 → 保留原授权/范围/本地记录并返回 false 提示重试**；**OS 已撤销但 `RootAuthStore.clear()` 失败 → 仍清空内存授权与范围、同步 UI/引擎并返回 false 警告**（下次启动不会恢复授权）。冷启动区分 `revoked`（永久错误：清陈旧授权记录并引导重新授权）与 `transient_error`（瞬时 IPC 错误：保留原授权/范围并提示稍后重试）；主工作台在只读授权下删除失败会提示并引导通过 Picker 重新授权写权限（返回真实 `rw`/`ro`，仍只读时如实提示，不假装成功）；全局快搜遇到只读授权仅提示「缺少写入权限」、不拉起 Picker，需回主工作台重新授权 | data/service + viewmodel + components |
| 失效目录自动清理 / 不可用提示 | 4.设置弹窗 | **已实现主要路径**：不可读根/目录不再被当成空目录静默提交，`EngineStatus.error/failedCount` 驱动顶栏「扫描失败 / 未索引 N 项」与重试；目录树单层读取失败显示错误条并可重试；授权被撤销/失效时清陈旧记录并出现「立即授权」引导；系统授权撤销未确认时保留本地授权与范围并提示重试（不误清）。未做：对用户勾选但磁盘上已不存在的子目录做自动清理（扫描时跳过并计入失败计数） | native + viewmodel + components |
| 多关键词高亮区间合并（重叠/相邻） | 5.高亮渲染 | **已实现**（`query.rs` 收集全部出现并合并重叠区间；拼音命中按音节边界还原并高亮原汉字，含全部多音字读音；前端 `HighlightUtils` 分段并裁剪越界区） | common/util + native/query |
| HighlightText 独立组件 | 5.高亮渲染 | 内联在 `ResultRow.ets` / `QuickResultRow.ets` | components |
| getCategoryMasks 由 Rust 导出 | 1.Rust 源码 | ArkTS 侧硬编码常量（`SearchKinds.ets`） | native + common/constants |
| 类型胶囊多选（位或） | 设计文档 | 侧边栏分类单选；顶部后缀多选；`type:` 语法支持多值并集（`type:image;video`） | viewmodel + query_parser |
| 高频目录优先排序 | 设计文档 | **已实现**：智能相关度（MatchClass 分层 + Frecency + 核心目录/浅层加分）；空查询按 mtime 排；仍支持名称/修改时间/大小三种手动排序 | native/rank + query |
| Frecency 暂停/清空入口 | `SPEC-SEARCH-V2` 用户故事 14 | **已实现**：设置抽屉「常用度加权排序」开关（持久化 `frecency_enabled`，切换后相关度查询即时重排）+「清除记录」二次确认；底层 `setFrecencyEnabled` / `clearFrecency`、VM `toggleFrecencyEnabled` / `clearFrecencyHistory` 已接线 | native + data + viewmodel + LauncherSettingsSheet/Index |
| 目录监听与 Overlay 增量 | `SPEC-SEARCH-V2` M3 | **已实现**：顶层高频目录 ≤8 个非递归 `fileIo.createWatcher` + 300ms 防抖 `refreshDir`；Overlay 支持精确/目录 tombstone、祖先目录 tombstone 不被新增清除、换代 `prune_before`、`ENOENT` 隐藏；监听失败记 `warn` 并降级为焦点/手动刷新 | native/overlay + data/service |
| 全局快搜与托盘常驻 | `SPEC-QUICK-LAUNCHER` | **已实现**：独立置顶悬浮窗（约 560vp 宽，零态 56vp，输入后展开类型快筛 + 最多 7 条结果，小屏高度受 640vp/72% 限制并可滚动），托盘常驻（关闭主窗默认隐藏到托盘，可关闭该行为；托盘注册失败提示并可重试）；默认热键 `Alt + Q`，回退 `Alt + Space` → `Ctrl + Alt + Q` | pages/QuickSearch + data/service + domain |
| 全局热键自定义录制 | 早期设计 | **主动改版为预设-only**：设置页仅提供 5 个预设组合（`Alt + Q` / `Alt + Space` / `Ctrl + Alt + Q` / `Ctrl + Alt + Space` / `Ctrl + Shift + Space`）；旧版本已保存的自定义热键仍兼容沿用；`HotkeyRecorder` 与录制器已删除 | domain + components + data/service |
| 快搜删除与主窗同步 | `SPEC-QUICK-LAUNCHER` | **已实现**：主工作台与快搜删除前均弹 V2 二次确认；确认后调用 `FileManagerServiceKit.deleteToTrash` 移入系统回收站（非永久删除），并通过协调器/Overlay 同步移除主列表与 Treemap（Treemap 失效重算） | viewmodel + data/service + components |
| 多选批量操作 | 后续迭代 | **已实现**：Ctrl/Shift 多选、批量复制文件/路径、批量移入回收站（确认框写明所选 N 项）；右键已选行遵循选区批量语义 | viewmodel + components |
| 最近搜索历史 | 后续迭代 | **已实现**：本地 Preferences 保存最近搜索词（置顶去重、上限截断），不联网 | domain/RecentSearchHistory + data + components |
| 空间分布（Treemap） | `SPEC-TREEMAP-VIEW` | **已实现**：Squarified 布局 + V4 元数据聚合、Canvas 绘制、滚轮缩放穿层、下钻/形变/相机动画、右侧 inspector、只读右键菜单（**不提供删除/复制文件**）、范围变化或下钻根失效自动回退 | native/treemap + viewmodel + components |
| 应用内删除 / 重命名 / 移动 / 回收站 | 5.高亮渲染等 | 删除（移入回收站）**已在主工作台与快搜实现**（二次确认；Treemap 不提供）；Treemap 仍为只读分析；重命名 / 移动 / 批量清理 / 永久删除未做 | viewmodel + data/service |
| 拼音子串语义 | `SPEC-SEARCH-V2` | **已实现并按边界收紧**：匹配必须从音节/汉字边界开始；`hang` 不命中「长沙」、`an` 不命中「项目」；`an` 命中「西安」；多音字全部读音组合（上限 16）匹配与高亮共用生成器与边界位图 | native/pinyin + query |
| 查询语法同键组合 | `SPEC-SEARCH-V2` | **已实现**：`size:` / `dm:` / `in:` 重复取交集；`file:`+`folder:`、`size:`+`folder:`、反向区间、空交集短路为 0 命中；无效日期拒绝；空 `ext:`/`type:` 退化为普通文件名；`in:` 已支持解析 | native/query_parser + query |

## 三、文档末尾提到的进阶扩展

- **全局快捷键唤起 + 窗口失焦自动隐藏** —— **已实现**（`SPEC-QUICK-LAUNCHER`）：默认 `Alt + Q`（回退 `Alt + Space` → `Ctrl + Alt + Q`），设置中从 5 个预设组合切换；托盘常驻、Light Dismiss、10 秒会话记忆均已落地；自定义录制器已改为预设-only。
- **Ctrl + C 复制文件本体到剪贴板** —— **已实现**：写入 UDMF `FileUri` 引用（非内容副本），支持多选批量复制；同时保留「复制路径」的纯文本剪贴板动作。

## 四、待决策的顶层分支（grill 用）

1. **架构底座分支**：`Arc<IndexStore>` 双缓冲与 16B 紧凑布局已实现；V4 双文件 `mmap` 已另行落地（`SPEC-MMAP-INDEX-V4`）；`getResultsSlice` 分页仍未做（一次最多 200 条），是否需要按需分页取决于百万级真机 Top-K 实测。
2. **目录范围分支**（已实施，见 `docs/adr/ADR-001-directory-scope-and-permission.md`）：一次性 Picker 选"个人"目录根 + `FILE_ACCESS_PERSIST` 持久化授权（RW 优先，RO 回退），替代三次权限弹窗；当前默认勾选桌面/文档/下载，任意层级目录树**已实现**。
   - **已决策 A：直接替代**——已移除 READ_WRITE_DESKTOP/DOCUMENTS/DOWNLOAD 三权限，全走 Picker URI 授权（`module.json5` 现在声明 `FILE_ACCESS_PERSIST` 与快搜置顶所需的 `WINDOW_TOPMOST`）。
   - **已决策 B：任意层级子文件夹**——树形浏览个人目录，可勾选任意层级文件夹作为索引根（**已实现**，`DirectoryScopeSheet` + `domain/SelectionModel`/`ExcludePolicy`/`RootExpansion`；`ScanRootManager` 已迁至 `data/service/`）。
   - **命门实测结论：通过**。2in1 上 Picker 需走 `存储位置 → user → 个人`（「主页」不可选）；`URI → /storage/Users/currentUser`；Rust readdir 用户根成功；`FILE_ACCESS_PERSIST` 为 normal/system_grant，声明即授予；**跨重启授权仍有效**，冷启动无需重新选目录。
   - 已决策 C：任意层级子文件夹用**根授权 + fileIo 递归枚举**（根 URI 覆盖整棵子树，不需要逐个 Picker）。
3. **交互分支**：打开文件、键盘导航、动作菜单、多选批量、删除确认、状态栏、列字段等均已实现；后续可调整的是小屏布局与焦点细节，而非从零补做。
4. **高亮正确性分支**：已补全"多关键词全部出现 + 重叠合并 + 拼音/多音字高亮 + UTF-16 对齐"；`HighlightUtils` 的 overlaps/越界/Emoji 切分有 domain 护栏用例。
5. **隐私与权限分支**：`PRIVACY.md` 已按实际权限（`FILE_ACCESS_PERSIST` + `WINDOW_TOPMOST`）、实际本地数据（偏好/最近搜索/热键/托盘偏好/frecency/索引快照/备份允许）与主动文件动作（复制文件、移入回收站、分享、全局热键）更新；日志不输出路径/文件名。
