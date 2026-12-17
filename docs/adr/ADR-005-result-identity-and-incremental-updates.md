# ADR-005：结果列表用 path 作身份，改为增量通知

- 状态：Accepted
- 日期：2026-12-05
- 关联：ADR-004（V2 状态管理）；`docs/GLOSSARY.md` 的「结果身份」「增量通知」

## 背景

`ResultList` 的 `LazyForEach` 键值是 `` `${hit.path}|${vm.query}|${vm.activeMask}` ``，
数据源只有一个 `setData()`，每次都调 `onDataReloaded()`。三个后果：

1. **换筛选 = 整表重建**。键值里带 query/mask，任何一次条件变化都会让所有键值失效，
   `LazyForEach` 全部重新走 `itemGenerator`，滚动位置被顶回顶部。
2. **扫描期间每 500ms 重建一次**。`SearchViewModel.startProgressPolling()` 每 500ms
   发现 `indexedCount` 变化就重搜并 `setData`，索引没扫完之前列表根本没法往下翻。
3. **键值语义被污染**。键值本应回答「这是哪一行」，现在被用来回答「这一行该画什么」，
   两件事混在一个字符串里，后面想加任何随搜索变化的内容都要继续往键值里拼。

## 决策

### 1. 键值只取 `path`

`LazyForEach(dataSource, item => ..., item => item.path)`。

前提是「同一时刻结果集内 path 唯一」。上游 `最小根集合归一化` 已经保证不会父子同传，
但身份唯一性是列表的命门，不能只靠上游：`ResultDataSource.apply()` 入口再做一次
`dedupeByPath`（保留首个）。上游漏一个的后果从「键值冲突、行错乱」降级为「少一条」。

### 2. 内容变化交给 `@ObservedV2` + `@Trace`，不靠键值

新增 `data/model/ResultItem.ets`：`readonly path` + `@Trace hit` + `@Trace ranges`
+ `@Trace showDivider`。同一个 path 的行对象被复用，只更新真的变了的字段。

官方依据（HarmonyOS 官方文档，经鸿蒙知识库 MCP 检索）：

- 《LazyForEach》使用限制原文：「LazyForEach 依赖生成的键值判断是否刷新子组件，**键值不变则不触发刷新**」；
  键值生成函数说明：「修改数据源中的一个数据项若不影响其生成的键值，则对应组件不会被更新」。
  → 所以「键值降为 path」必须同时给出另一条刷新通路，否则高亮会静默失效。
- 《@ObservedV2 装饰器和 @Trace 装饰器》：「@ObservedV2 与 @Trace 配套使用……
  被 @Trace 装饰的属性变化时，会触发该属性绑定的 UI 组件刷新」。
- 《@Param 装饰器》示例注释：「允许在子组件中更改对象中属性……当属性被 @Trace 装饰时，
  可观测到对应 UI 刷新」——@Param 传引用，子组件读到的 `@Trace` 字段变化能驱动自身重绘。

**放弃的备选：保留裸 `SearchHit` + `notifyDataChange` 刷新。**
官方 FAQ《LazyForEach 懒加载界面不刷新问题定位》给的方案一是「把 RELOAD 换成 CHANGE，
CHANGE 会重新渲染数据对应组件」；但同一份《LazyForEach》指南的使用限制又写着
「使用 onDataChange 更新 UI 时，需要生成不同于原来的键值来触发组件刷新」。
两处表述互相冲突，赌错的表现是「高亮不刷新且没有任何报错」——这个坑本工程已经踩过一次。
`@Trace` 那条路径有明确的属性级观测定义，不依赖框架对「键值未变时 CHANGE 是否重建」的隐式行为。

### 3. 增量粒度：只做 insert / delete，不做 move（历史方案，已被下方「迁移到 Repeat」作废）

> **历史注记（2026-12-17）**：本节描述的 `domain/ListDiff.ets`（`planListDiff`）、`ResultDataSource`
> 与 `cases/listdiff.test.ts` 已随「迁移到 Repeat」全部删除，现行实现是 `domain/ResultMerge.ets` 的
> `planMerge` 与 `tools/domain-guard/cases/resultmerge.test.ts`；保留本节仅用于记录当时为何不做 move。
> 下文出现 `ListDiff` / `listdiff.test.ts` 的引用均指已删除的历史文件，不是当前仓库路径。

差异计算在 `domain/ListDiff.ets`（纯函数，`planListDiff(prev, next)` 返回可顺序执行的操作），
数据源只负责 `splice` + 通知。

不实现 `onDataMove` 的理由：唯一会真正改变相对顺序的场景是**空查询下的 mtime 重排**
（非空查询按扫描插入顺序返回，扫描期间是纯尾部追加）。`onDataMove` 需要正确的 from/to 映射，
算错一次就是整表错位；用「先删后插」表达同样的结果，代价只是被移动的行重建一次。
`cases/listdiff.test.ts`（历史文件，已随 ListDiff 删除；同类伪随机不变量现由 `cases/resultmerge.test.ts` 的 `planMerge` 用例承接）里用 200 组伪随机用例断言「应用操作后的数组 === 目标数组」，
把下标在连续 splice 中失效这类错误挡在提交前。

操作数 ≥ 120 时退回 `onDataReloaded()`：这个量级意味着结果集几乎全换（用户刚改条件），
此时回顶本来就是预期行为，逐条通知反而更贵。重载之所以安全，是因为内容已由 `@Trace` 驱动，
键值相同的老节点即使被复用，显示的也是更新后的 `ranges`。

### 4. 分割线标志由数据源维护

原实现 `dividerVisible: index < resultCount - 1` 由列表 builder 传入。键值降为 path 之后，
「后面多了一行」不会让前面的行重建，旧行会留着一条悬空的分割线。
因此 `showDivider` 挪进 `ResultItem`，由 `apply()` 在结构稳定后按位置写一次，只写真的变了的项。

### 5. 回顶是业务判断，放在 ViewModel

`SearchViewModel` 暴露 `@Trace scrollResetToken`：用户主动改关键词/筛选 → +1；
引擎推进（扫描增量、500ms 轮询）→ 不动。`ResultList` 用 `@Monitor('scrollResetToken')`
调 `scrollToIndex(0)`。ViewModel 不持有 `Scroller`（渲染层的东西不进 ViewModel）。

## 后果

- 扫描期间可以正常滚动、悬停、看高亮，列表不再每半秒重排。
- 换关键词/筛选回顶部；扫描增量保持位置。两者都由 `doSearch(userInitiated)` 区分。
- `ResultItem` 的 `update()` 返回「是否真的变了」，避免扫描期间对整屏行重复赋 `@Trace` 字段。
- 已知限制：`List` 里同时存在「头部让位用的透明 `ListItem`」和一个 `LazyForEach`
  （官方建议容器内只放一个 `LazyForEach`）。`onDataAdd(index)` 的下标是否会被让位项偏移，
  必须在真机/模拟器上验证——见下方实测项。
- 未做：`getResultsSlice` 分页（`MAX_RESULTS=200` 全量返回）；`@Reusable` 节点复用。

## 实测（2026-12-05，2in1 模拟器 3120×2080）

| 验证项 | 结果 |
| --- | --- |
| 键值降为 path 后高亮仍刷新 | 13 项（`df`）→ 追加 `x` 变 `dfx`：日志 `+0 -5 ~8 = 8`，删 5 行、8 行区间由 `df` 变 `dfx`，无残留旧行 |
| 反向回退（重新插入） | 退格回 `df`：`+5 -0 ~8 = 13`，5 行按原位置插回第 5..9 位，高亮回到 2 字符 |
| 占位项是否偏移 `onDataAdd` 下标 | 未偏移：插入位置与 Rust 返回顺序一致，没有整体错位一格 |
| 分割线标志 | 4 项结果时 3 条分割线，最后一行下方无线；`500 → 4` 的整体重载路径同样正确 |
| 主动回顶 | 500 项滚到中段后点「文档」：`+15 -500`，回到顶部，首行完整可见 |
| 空结果往返 | `zzzz` → `+0 -500 = 0` 空态正常；清空 → `+500 -0 = 500` 列表恢复且停在顶部 |
| 悬停未回退 | 三行依次悬停，行带像素均值 243 / 255 / 255，只有当前行亮，无拖影 |
| 纯逻辑护栏 | `bash tools/check.sh` 90 项全绿（首次落地 `planListDiff` 时；后续迁 Repeat 后为 85 项，见下节） |
| **未验证** | 扫描期增量。本机热扫仅 504ms，无法在滚动中制造出轮询窗口；需在真机大目录（数万文件）上复测「扫描中滚动不跳」 |

---

## 后续演进：迁移到 Repeat，删除 IDataSource（2026-12-05，commit 5fff331 + 本次）

本 ADR 上面的方案建立在 `LazyForEach` + 手写 `IDataSource` 之上。当天晚些时候按官方
《Repeat：可复用的循环渲染》重新评估，结论是**换掉实现，保留结论**：

- 「结果身份 = path」「内容变化走 @Trace」「主动回顶 / 被动保持」三条决策不变；
- 「手写 diff + 增量通知」整段作废——Repeat 自己监听状态数组，按索引对齐 + item 比较，
  框架负责节点更新/复用；
- `ResultItem` 继续保留，职责从「LazyForEach 的键值身份」变成「Repeat 的 item 身份 +
  @Trace 高亮载体」。

### 为什么换

1. **官方使用限制直接命中旧结构**：Repeat 文档写明「滚动容器内只能包含一个 Repeat，
   不建议同时包含 ListItem、ForEach、LazyForEach」。首行让位一直靠一个透明 `ListItem`
   占位，属于在违规边缘试探。
2. **能删 235 行最容易出 bug 的代码**：`planListDiff` + `ResultDataSource` 全部删除，
   只留 `planMerge`（纯字符串、10 项用例含 200 组伪随机）。
3. **更新语义更明确**：懒加载模式「键值变化或数据变化都会刷新」；全量加载模式
   「键值相同即使数据变也不刷新」——后者是坑，所以 `.virtualScroll()` 必写。

### 实现要点

- `ResultList`：`Repeat<ResultItem>(vm.hits).each(...).key(path).virtualScroll()`；
  头部让位改 `List.contentStartOffset(topInset + 16)`，删掉透明占位项。
- `SearchViewModel.applyHits`：`planMerge` 给出「复用旧数组哪个下标 / 新建 / 丢弃」，
  复用时只调 `item.update(hit)`（内部先比较，没变就不写 @Trace）。
- `showDivider` 在去重之后统一重算，仍写进 `ResultItem` 本身。

### 实测

| 验证项 | 结果 |
| --- | --- |
| 复用确实发生 | `pdf` 4 条 `new=0 reuse=4`；`df` 13 条 `reuse=13`；`dfx` 8 条 `reuse=8` |
| 复用对象上高亮仍刷新 | `df`（2 字符）→ `dfx`（3 字符）8 行全部复用，截图显示高亮变 `dfx` |
| 新增 + 复用混合 | 退格回 `df`：`new=5 reuse=8 = 13`，5 条 pdf 新建、8 条 dfx 复用 |
| 空结果往返 | `pdfx` → 0 条空态；退格 → 4 条，无残留 |
| 首行间距 | 占位项删除后首个 `ListItem` 从 y=457 变 y=700；与筛选条间距 13px → 28px，12vp 圆角完整 |
| 悬停 | 三行 243 / 255 / 255 依次切换 |
| 护栏 | 85 项全绿（删 15 项 ListDiff、加 10 项 ResultMerge） |

### 当时发现：重新扫描必然回顶（已在本轮后续修复）

旧实现里 `start_scan()` 第一件事是 `index.clear()`，日志是
`results new=0 = 0` → 623ms 后 `results new=500`。列表经历 500 → 0 → 500，
`maintainVisibleContentPosition` 在这种路径上无效，因为列表真的被清空过一次。
这一条直接促成了下面的「引擎增量扫描」小节：不清空索引、原地合并、删除收尾提交。

---

## 引擎增量扫描（2026-12-05，Rust 侧，未提交）

### 问题

`start_scan()` 第一件事是 `index.clear()`，索引由 500 → 0 → 500。上面的
`maintainVisibleContentPosition` 对此无效：列表真的被清空过一次，位置没有锚点。
而且「清空」与「重扫」之间用户完全搜不到东西，这段时间长度正比于目录规模。

### 决策：`FileIndex` 是 generation / scanning / dirty / revision 的唯一真相源

```
IndexData {
    list:      Vec<Arc<FileEntry>>,   // 与 seen_gen 严格同长同序
    by_path:   HashMap<Arc<str>, usize>,
    seen_gen:  Vec<u64>,              // 每条在最近一次扫描里被见到的代数
    generation: u64,                  // 当前生效的扫描代
    scanning:  bool,
    dirty:     bool,                  // 本代是否有真实新增/更新
}
```

四个状态字段与条目数据放在**同一把 `RwLock` 里**，不再分散在 `engine` 的
`AtomicU64` + `RwLock<bool>` 上。理由：`scanning` / `generation` 必须和
「谁有权删条目」一起原子变化，两份状态放在两个同步原语里必然能观察到中间态。

### 代际门禁：三个入口全在同一把写锁内

| 入口 | 写锁内做的事 |
| --- | --- |
| `begin_generation()` | `generation += 1`；`scanning = true`；返回新代号。**不清 `dirty`**——上一代被打断时的真实变化要在下次成功收尾时补发布 |
| `upsert_batch(batch, gen)` | 先复核 `gen == generation`，不等则整批丢弃（返回空 stat 并清空调用方的 batch）；否则逐条三态合并并写 `seen_gen[i] = gen` |
| `commit_generation(gen)` | 复核代际 → `retain_seen_locked` 删除本轮没见到的 → `scanning = false` → `dirty‖removed` 时发布 revision。**返回 `None` 表示已被换代取代，调用方直接退出**，不删任何条目 |

这一条修的是明确的正确性 bug：旧扫描通过「stale 检查」后被换代，若它的
`retain_seen(old_gen)` 先跑，会把新扫描刚写入 `seen_gen = new_gen` 的条目全部当垃圾删光，
并把 `scanning` 误置 false —— UI 显示「扫描完成」但索引为空。触发路径真实可达：
冷启动扫描未完成时进目录页保存配置 → `updateScanRoots` → 第二次 `start_scan`。
`index::tests::stale_generation_cannot_commit_or_finish`（现名；`index.rs` 中仍用 `Barrier` 确定性复现此路径）验证过期代际既不能提交也不能结束本轮扫描。

### revision：`AtomicU32`，只在成功收尾发布一次

- **类型必须是 u32**：`u64` 经 napi-ohos 会变成 JS `BigInt`，ArkTS 侧比较/序列化都要特殊处理。
  同理 `count` 用 `u32::try_from(..).unwrap_or(u32::MAX)` 饱和，`size` 用字符串。
- **只在 `commit_generation` 里 `fetch_add(1)`**：扫描过程中逐批推进会让 ArkTS 的
  500ms 轮询每次都判「有新结果」，等于把抖动请回来。
- **纯重扫不推进**：内容完全一致时 `dirty == false && removed == 0`，revision 不变。
  只有「改名这类条目数不变但内容变了」的场景才需要 revision —— 单看 `count` 会漏掉它。

### 查询路径：`Vec<Arc<FileEntry>>` 出锁后匹配

`search()` 在读锁内只做 `list.clone()`（O(n) 次原子自增，不复制任何字符串），
出锁后交给 `query::search` 做 memmem 匹配。扫描线程因此不会被一次查询长时间挡在写锁外，
`SearchHit.entry` 也是 `Arc<FileEntry>`，命中结果不复制条目内容。

排序由 `query::by_recency` 定死（mtime 倒序，同 mtime 按 name 升序），
**不依赖 `Vec` 里的存储位置**：索引支持原地 upsert 与 `swap_remove`，位置会变，
若顺序跟着位置走，同一个词搜两次可能得到不同顺序。

### 连带简化

- `engine.rs` 删掉 `AtomicU64 generation` / `RwLock<bool> scanning` 与 4 个转发方法，
  `status()` 只返回 `(IndexSnapshot, Vec<String>)`，快照由索引一次取齐。
- `scanner.rs` 的 `ScanErrors { walk, metadata, no_name }` 在收尾日志里一并打印，
  否则用户只看到「条数偏少」却无从排查。
- NAPI 的 `ProgressEvent` / `registerProgressCallback` / TSFN 通路全工程零调用方
  （ArkTS 一直走 `getStatus` 轮询），整条删除，避免误导后来者。

---

## 引擎紧凑存储与两阶段扫描演进（2026-12-06）

- **存储结构**：`FileIndex` 由可变 `Vec<Arc<FileEntry>>` 升级为不可变 `Arc<IndexStore>`（16B `CompactEntry` + 双字节池 + CSR 目录索引）与 16B 无锁 `MetaCell`（`size: AtomicU64` + `mtime: AtomicU32` + 单字原子 `word: AtomicU32`，seqlock 保证无撕裂读且 `verified`/`failed` 严格互斥；编译期断言 `size_of::<MetaCell>() == 16`）。
- **两阶段扫描**：
  1. 阶段一（命名空间）：`commit_namespace` 原子发布新 `IndexStore`，立刻置 `scanning = false`、`calibrating = true` 并递增 `revision`，列表瞬间可搜；
  2. 阶段二（元数据校准）：后台按目录 `fstatat` 校准 `size`/`mtime`，首批热目录完成后通过 `notify_hot_calibrated` 触发一次轻量 `revision` 刷新，让默认按修改时间排序的前 200 条尽早就位；全部完成后 `finish_calibration` 置 `calibrating = false`。
- **快照与并发保护**：`SearchEngine` 用单把 `RwLock<EngineConfig>` 原子读写扫描配置，用 `Mutex` + 单调序号串行化快照落盘，`flushSnapshot` 同步写盘，防止冷启动恢复或退后台落盘产生乱序覆盖。

