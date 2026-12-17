# Spec：闪搜（SnapFind）下一代搜索引擎与桌面交互升级（Search V2）

> **文档角色**：正式技术规格与分阶段实施计划书（供实现方按里程碑逐阶段开发、审核方逐阶段验收）。  
> **适用项目**：`fileSearch_ohos`（HarmonyOS PC / 2in1，ArkTS ArkUI V2 + Rust N-API）。  
> **实施里程碑**：`M1 (P0)` 智能排序与中文拼音检索 → `M2 (P1)` 统一搜索语法、内联 Token 与相似结果 → `M3 (P2)` 异步取消、递增收窄与 Overlay 增量层。每个里程碑均可独立编译、独立通过护栏测试、独立发版。

---

## Problem Statement

当前闪搜已经跑通「单次持久化授权 → 两阶段扫描 → 紧凑内存索引 → 毫秒级子串检索 → 视口水合 → 二进制快照秒开」的核心闭环，但在真实高频桌面办公场景中，距离“世界第一体验的极速本地文件搜索工具”仍有五大体验与性能断层：

1. **排序机械，首条不够“懂你”**：当前仅支持按「修改时间 / 名称 / 大小」静态排序，缺乏「相关度排序」与用户访问习惯（Frecency）。当用户搜索 `报告` 时，最常用的 `报告.docx` 可能排在大量 `2024_历史报告_备份.docx` 之后。
2. **不支持中文拼音检索**：中文 PC 用户常在英文输入法状态下直接敲 `baogao`、`bg` 或中英混搜 `2026 bg` 查找中文文件；当前纯字面 `memmem` 子串匹配完全无法命中。
3. **缺少统一查询语法与高效组合筛选**：用户无法在搜索框直接输入 `ext:pdf;docx`、`size:>10mb`、`dm:今天`、`docs/report` 等高频条件，也无法像现代桌面工具那样将手打条件自动转化为可点击删除的内联 Token 胶囊。
4. **容错与性能的平衡缺失**：既没有英文跳字模糊匹配（如 `rprt` → `report`）来兜底拼写简写，也缺少针对重复文件名的去重与位掩码预过滤；同时搜索仍是同步 N-API 调用，搭配 120ms 前端防抖，在数据量增长到 50 万～100 万级时存在阻塞 UI 线程与输入不够“跟手”的风险。
5. **全量扫描后的零星变更感知滞后**：新下载或已删除的文件在下次全量重扫前无法即时反映在结果中（即使视口水合已发现 `ENOENT`）。

---

## Solution

以「**性能更强、架构更清晰、体验超越桌面标杆**」为目标，分三个里程碑对闪搜的 Rust 引擎与 ArkUI V2 交互层进行系统性升级：

1. **M1（P0）——让第一条结果就是用户想要的**：
   - Rust 引擎引入 **唯一文件名去重池（Name Interning）+ 内联 32-bit `char_mask` 位掩码**，并构建轻量内置 **中文拼音索引**（全拼 + 首字母 + 常用多音字 + 原文汉字高亮反查）。
   - 新增「**智能相关度排序**」作为有搜索词时的默认排序（空查询自动回退「最近修改」），综合 `MatchClass` 分层、路径深度与核心目录权重、以及持久化 **Frecency（频率 × 14 天半衰期衰减）**。
2. **M2（P1）——小白点得顺手、极客全键盘飞起**：
   - 建立 **统一查询语法解析器（Single Source of Truth）**，支持 `ext:` / `*.`、`type:`、`size:`、`dm:`（含中英文自然时间词）、`file:` / `folder:`、`dir/name`、`'exact`。
   - 搜索框升级为 **统一视觉外框 + 内联 Token 胶囊**：保留并精简现有后缀栏与侧边栏分类，同时新增大小/时间快捷筛选弹窗；UI 点击与手打语法（敲空格且非 IME 组合态）双向实时同步，窄窗自动折叠为计数胶囊。
   - 引入 **“相似结果”按需折叠行**：拼音作为一等公民直接出在主列表；跳字模糊默认收在底部折叠行，按需点击/回车展开，仅当主结果为 0 时自动展开。
3. **M3（P2）——百万级文件依旧零卡顿、零闪烁、实时新鲜**：
   - 搜索主路径升级为 **Rust 后台线程池异步执行（`napi AsyncTask`）+ `search_seq` 过期丢弃 + `AtomicBool` 分块取消 + `within` 输入递增收窄缓存**；前端防抖降至 16~30ms，采用 **Stale-while-revalidate** 杜绝列表闪烁。
   - 引入 **Overlay 增量变更层**：水合发现 `ENOENT` 即时隐藏、支持单目录局部刷新，并对高频顶层目录预留浅层系统文件监听钩子。

---

## User Stories

### M1（P0）：中文拼音检索与智能相关度排序

1. As a HarmonyOS PC user, I want to type full pinyin (e.g. `baogao`) in the search box without switching IME, so that I can immediately find `报告.docx` in the main result list.
2. As a HarmonyOS PC user, I want to type pinyin initials (e.g. `bg` or `xmjd`), so that I can locate `报告.docx` or `项目进度.xlsx` with minimal keystrokes.
3. As a HarmonyOS PC user, I want polyphonic Chinese characters (e.g. `银行` matching both `yinhang` and `yinxing`, `重庆` matching `chongqing`) to be recognized, so that common pronunciation ambiguities never cause missed files.
4. As a HarmonyOS PC user, I want mixed multi-word queries (e.g. `2026 bg` or `baogao pdf`) to match files where each term independently matches literally or via pinyin, so that I can combine numbers, English words, and pinyin freely.
5. As a HarmonyOS PC user, I want the original Chinese characters corresponding to my pinyin input to be highlighted in the result row, so that I immediately understand why a file matched.
6. As a HarmonyOS PC user, I want literal matches (e.g. `bg.png`) to rank above pinyin matches (e.g. `报告.docx`) when searching `bg`, so that exact English filenames are never buried by Chinese files.
7. As a HarmonyOS PC user, I want search results with a non-empty query to be sorted by "Smart Relevance" by default, so that the most exact match appears at the top without manual sorting.
8. As a HarmonyOS PC user, I want exact filename/stem matches to always rank above prefix matches, which rank above substring matches, so that `report.pdf` always beats `2025_annual_report_backup.pdf`.
9. As a HarmonyOS PC user, I want empty queries to automatically fall back to "Recently Modified" order while keeping "Smart Relevance" selected, so that opening SnapFind shows my latest files immediately.
10. As a HarmonyOS PC user, I want my manual sort selection (Modified Time, Name, or Size) to be respected across queries until I switch back to Smart Relevance, so that I stay in control when browsing by size or date.
11. As a HarmonyOS PC user, I want files I frequently open, QuickLook-preview, or reveal in File Manager to automatically rank higher among same-quality matches, so that my active working copy beats dozens of archived duplicates.
12. As a HarmonyOS PC user, I want old visits to decay over time (14-day half-life) and repeated clicks within 30 seconds to count only once, so that my ranking reflects current habits rather than burst clicks from months ago.
13. As a HarmonyOS PC user, I want files in my primary user folders (e.g. Desktop, Documents) and shallower paths to receive a gentle tie-breaking boost over deeply nested paths, so that my own documents surface above buried dependency files.
14. As a HarmonyOS PC user, I want a toggle to pause Frecency tracking and a one-click button to clear my visit history, so that I have full privacy control over my local usage data.（实现现状：底层 `setFrecencyEnabled` / `clearFrecency` N-API、`frecency.json` 持久化与 VM 方法 `toggleFrecencyEnabled` / `clearFrecencyHistory` 已存在，但当前界面尚未暴露开关/清空入口，见 `docs/FEATURE-GAP.md`；不在 UI 中伪称已提供。）
15. As a HarmonyOS PC user, I want the upgraded index with pinyin and deduplicated name pool to stay memory-efficient (within +5 MB overhead for 200k entries), so that SnapFind remains lightweight alongside heavy desktop apps.

### M2（P1）：统一搜索语法、内联 Token 胶囊与相似结果

16. As a power user, I want to type `ext:pdf;docx` or `*.png` in the search box, so that I can filter by one or multiple extensions without lifting my hands from the keyboard.
17. As a power user, I want to type `type:image;video` or `type:document` in the search box, so that I can filter by file category via keyboard.
18. As a power user, I want to type `size:>10mb`, `size:1mb..50mb`, or `size:large` (supporting `empty`, `tiny`, `small`, `medium`, `large`, `huge`, `gigantic`), so that I can quickly hunt down large or empty files.
19. As a power user, I want to type `dm:today`, `dm:7d`, `dm:24h`, `dm:2026-11`, `dm:>2026-01-01`, or localized Chinese keywords like `dm:今天`, `dm:本周`, `dm:本月`, so that I can filter by modification time naturally.
20. As a power user, I want to type `file:` or `folder:` to restrict results exclusively to files or folders, so that I can narrow ambiguous searches rapidly.
21. As a power user, I want to type `docs/report` (or `docs\report`) so that the prefix matches the containing folder path and the final segment matches the filename, so that I can locate files inside a specific directory context.
22. As a power user, I want to prefix a query with `'` (e.g. `'report`) to force strict literal matching (disabling pinyin and similar results), so that I can get zero-noise exact lookups when needed.
23. As a user, I want unrecognized `foo:` patterns to be treated as ordinary filename text rather than throwing a syntax error, so that searching filenames containing colons never breaks.
24. As a user, I want a typed filter condition followed by a space (outside IME composition) to automatically turn into a visual inline Token pill inside the search box, so that active filters are unmistakable at a glance.
25. As a user, I want clicking `×` on an inline Token pill or pressing `Backspace` at the start of an empty text input to remove the filter immediately, so that editing filters feels effortless.
26. As a user, I want inline Token pills to collapse into a single summary pill (e.g. `3 个条件 ×` with tooltip) when the window is narrow, so that I always have enough horizontal room to keep typing.
27. As a user, I want my Chinese IME composition (Pinyin candidate bar) to never be disrupted or lose cursor position when inline Tokens exist, so that typing Chinese stays 100% native and glitch-free.
28. As a user, I want clicking sidebar categories, quick extension pills, or the new Size/Date quick-filter popover to stay in two-way sync with the search box's inline Tokens and underlying query model, so that there are never conflicting or "ghost" filters.
29. As a user, I want filter-only queries (e.g. `ext:pdf dm:7d` with no name text) to return matching files sorted by most recently modified by default, so that I can browse recent files of a given type effortlessly.
30. As a user, I want English subsequence fuzzy matches (e.g. `rprt` → `report.pdf`) to sit collapsed behind a "Similar Results" row at the bottom of the list by default, so that primary search results stay fast and noise-free.
31. As a user, I want to click or navigate with `↑/↓` onto the "Similar Results" row and press `Enter`/`Space` to expand or collapse it, so that full keyboard workflow remains unbroken.
32. As a user, I want the "Similar Results" section to expand automatically with a clear notice whenever zero exact/pinyin matches are found, so that typos or abbreviations still rescue my search without extra clicks.

### M3（P2）：异步取消、递增收窄与 Overlay 增量变更

33. As a HarmonyOS PC user, I want search execution to run on a Rust background thread pool without blocking the ArkUI main thread, so that scrolling, typing, and window resizing remain locked at 60/120fps even with 1,000,000 indexed files.
34. As a HarmonyOS PC user, I want typing fast to immediately cancel any in-flight stale search at chunk boundaries and discard out-of-order responses via `search_seq`, so that results never jump backwards to an older keystroke.
35. As a HarmonyOS PC user, I want continuous refinement typing (e.g. `pro` → `proj` → `project`) to search only within the previous query's matched candidate set, so that subsequent keystrokes feel instantaneous.
36. As a HarmonyOS PC user, I want the result list to keep showing the previous results until the new query finishes (Stale-while-revalidate), so that rapid typing never causes jarring empty-state flashing.
37. As a HarmonyOS PC user, I want files that fail viewport hydration with `ENOENT` (deleted on disk) to be immediately recorded in the Overlay and hidden from subsequent searches, so that dead ghost entries disappear without waiting for a full rescan.
38. As a HarmonyOS PC user, I want to trigger a fast single-directory refresh (or receive shallow watcher events for top-level folders like Desktop/Documents/Download) that updates the Overlay immediately, so that newly downloaded or created files appear in search right away.
39. As a HarmonyOS PC user, I want Overlay records to be automatically pruned by sequence number once a background full scan publishes a newer `IndexStore` generation, so that memory stays bounded and never drifts from disk truth.

---

## Implementation Decisions

### 0. 跨里程碑核心架构原则与合规边界

1. **洁净室实现原则（Clean-Room Mandate）**：参考对象 Arke 使用 AGPL-3.0 协议，而闪搜为专有项目。所有算法、数据结构与 UI 交互均须基于本 Spec 从零洁净室设计实现，**严禁复制或改写任何 AGPL-3.0 源码**。中文拼音读音表须基于公开的 **Unicode CLDR Han-Latin** 数据或宽松协议（MIT/Apache-2.0）词表自行构建，并在构建脚本中标明数据来源。
2. **严格遵守现有工程约定**：
   - 所有 64 位字节数跨 N-API 边界一律使用十进制 `String`（禁用 JS `BigInt`）。
   - ArkUI 侧严格遵守 **ADR-004（ArkUI V2 `@ObservedV2`/`@Trace`）** 与 **ADR-005（结果身份为 `path`、增量更新复用 `ResultItem`、主动刷新回顶 / 被动刷新保滚动位）**。
   - 不修改 `MetaCell` 的 16B `seqlock` 内存布局（`size: AtomicU64` + `mtime: AtomicU32` + 单字原子状态位 `word: AtomicU32`，编译期断言 16B）；所有新结构严守无锁读 / `parking_lot` 锁分级规则，禁止在持锁期间做磁盘 I/O。
   - 保持 `domain/` 层 100% 纯 TypeScript（零 HarmonyOS SDK 依赖），可直接在 Node.js 护栏中运行。

---

### 1. Milestone 1（P0）：紧凑去重名池 + 中文拼音 + 智能相关度与 Frecency

#### 1.1 Rust 侧唯一名去重池与内联 `char_mask`（改造 `IndexStore`）
- **唯一名池（Name Pool）**：在 `IndexStore` 构建阶段，按小写文件名对全盘条目去重，每条 `CompactEntry` 改为引用 `name_id: u32`（指向唯一名表），原始大小写不同的同名文件仅在 `orig_arena` 按需保留差异，或按 `(lower_name, orig_name)` 轻量去重。
- **32-bit `char_mask`**：为每个唯一名计算 32 位字符存在位掩码：
  - `bit 0..25`：`a`..`z`
  - `bit 26..30`：数字分桶（`0-9` 映射到 5 bit）
  - `bit 31`：含非 ASCII 字符（`MASK_NON_ASCII`）
  - 匹配前仅需 `(entry_mask & needle_mask) == needle_mask` 一次位与即可短路淘汰绝大多数不匹配文件名。
- **紧凑拼音表（新建 `pinyin` 模块）**：
  - 内置 `U+4E00..U+9FFF` 紧凑 `u16` 映射表（约 42 KB，`OnceLock` 惰性初始化）+ 常用多音字小表（如 行/重/长/乐/发/校/调/数/参/藏/处 等高频工作文档用字）。
  - 仅对 `mask & MASK_NON_ASCII != 0` 的唯一名生成拼写：对每个多音字展开 1 个首选读音 + 每个位置的全部备选读音（alt indices `1..readings.len()`），读音组合数上限 `MAX_READING_COMBOS = 16`；每个组合生成「全拼 + 首字母」两种拼写（去重），并为其拼写集合计算独立的 `pinyin_mask: u32`。
  - 每条拼写附带音节边界位图（`pinyin_arena`：`[pinyin_mask:u32][count:u8] ([len:u16][text bytes][boundary bitmap: ceil((len+1)/8) bytes])*`，bit i 表示字节偏移 i 是音节/汉字起点，ASCII 按字节 `i` 为起点）。
  - 内存预算：20 万条目场景下，去重名池可抵消约 30%~40% 文件名冗余，叠加拼音数据后，相对当前 `IndexStore` 的**净内存增量严格控制在 +5 MB 以内**。
- **多词 AND 拼音匹配与高亮反查**：
  - 查询的每个词独立尝试：① 字面子串匹配；② 若未命中且词为纯 ASCII 字母，在 `pinyin_mask` 过关后匹配全拼/首字母，且**命中必须从音节/汉字边界开始**（`hang` 不再命中「长沙 chang」内部的 hang，`an` 不再命中「项目 xiang」内部的 an；`yinhang`/`yinxing` 命中「银行」，`an` 命中「西安」，`xm`/`xiaoming`/`ming` 命中「小明」）。
  - 匹配与高亮共用同一套读音组合生成器与边界规则（含第三读音，如 `zhuolu` 可命中并高亮「着陆」）。仅对最终入选 Top-K（≤200 条）执行高亮区间计算：字面命中直接转 UTF-16 码元；拼音命中通过按需重算的 `char_origin` 映射表把命中的拼音片段还原为原汉字字符索引，再合并重叠/相邻区间并转 UTF-16 码元（完全复用现有 `MatchRange` 契约，前端零改动即可高亮中文）。

#### 1.2 智能相关度排序与 Frecency（新增 `rank` + `frecency` 模块）
- **排序枚举扩展**：`SortField` 新增 `Relevance = 3`（前端常量 `SORT_RELEVANCE = 3`）。
  - 规则：当 `sortField == Relevance` 且查询文本无文件名词（空查询或纯筛选条件）时，引擎内部自动按 `Mtime DESC` 排序；有文件名词时按相关度降序排序。
- **分层打分模型（严格全序，杜绝越级）**：
  - 第一级 `MatchClass`（高到低）：
    1. `Exact`（完整文件名或去后缀 stem 与查询完全一致，且为字面命中）
    2. `Prefix`（字面命中且以首词开头）
    3. `Contains`（全部词均为字面子串命中）
    4. `PinyinExactOrPrefix`（含拼音命中，且对应完整匹配或首字匹配）
    5. `PinyinContains`（含拼音子串命中）
    6. `Fuzzy`（仅在 M2 相似结果通道使用）
  - 第二级同级微调总分 `score: i32`（实现见 `native/src/rank.rs`）：基础分只由 `MatchClass` 决定，固定为 `Exact=100`、`Prefix=80`、`Contains=40`、`PinyinExactOrPrefix=45`、`PinyinContains=24`（拼音基础分已按约 0.75 折算；主命中没有额外的词距/紧密度加分；跳字模糊子序列的连续/边界/间隙评分由 `fuzzy.rs` 在其独立通道内计算）：
    - **Frecency 加分**：`min(64, round(24.0 * ln(1.0 + decayed_weight)))`
    - **路径权重**：位于核心用户目录（路径任一段为 Desktop/Documents/Download/Downloads）`+8`；目录路径分隔符数量超过 5 的每多一层 `-1`（封顶 `-8`）。
  - 第三级 Tie-breaker：路径更短者优先 → 字典序稳定兜底。
- **FrecencyStore 持久化**：
  - 参数：`HALF_LIFE = 14 天`、`REPEAT_GAP = 30 秒`、`MAX_ITEMS = 500`、`FORGET_BELOW = 0.05`。
  - 存储在应用沙箱 `filesDir/frecency.json`（与索引快照目录分离，不进入配置导出），写入做 2 秒防抖 + 原子 rename。当前界面尚未暴露「暂停 Frecency / 清空历史」入口（底层接口与 VM 方法已就绪），留待后续版本补齐。
  - N-API 新增接口：
    - `recordVisit(path: string, isDir: boolean): void`（打开文件、打开目录且无高亮定位、系统快速预览、定位父目录、复制文件时调用；打开目录并高亮子项时不记）
    - `setFrecencyEnabled(enabled: boolean): void`
    - `clearFrecency(): void`

---

### 2. Milestone 2（P1）：统一查询语法、内联 Token 与相似结果

#### 2.1 统一查询语法解析器（Rust `query_parser` + ArkTS `domain/QueryTokens` 同构契约）
- 支持的语法集合：
  | 语法 | 示例 | 语义 |
  | :--- | :--- | :--- |
  | `ext:` / `*.` | `ext:pdf;docx`、`*.png` | 扩展名白名单（多值 `;` 分隔，自动去前导点与小写化；空 `ext:` / `ext:;` 退化为普通文件名文本，不匹配全部文件；尾部分隔符忽略） |
  | `type:` | `type:image;video`、`type:doc` | 映射到现有 `file_kind` 位掩码（支持中英文别名；多值为并集；没有有效类型时退化为普通文件名文本；尾部分隔符忽略） |
  | `size:` | `size:>10mb`、`size:1mb..50mb`、`size:large` | 字节区间过滤（隐含仅限文件）；预设档位：`empty`(0)、`tiny`(≤16KB)、`small`(16KB..1MB)、`medium`(1MB..16MB)、`large`(16MB..128MB)、`huge`(128MB..1GB)、`gigantic`(>1GB)；多个 `size:` 取交集；反向区间（如 `size:50mb..1mb`）判为空结果 |
  | `dm:` | `dm:today`、`dm:7d`、`dm:24h`、`dm:2026-11`、`dm:>2026-01-01`、`dm:今天`、`dm:本周`、`dm:本月` | 修改时间闭开区间 `[start, end)`（按本地时区偏移计算）；`7d`/`24h`/`2w` 等相对时间为 `[now-delta, now+1)`，不命中未来 mtime；多个 `dm:` 取交集；`dm:2026-02-31` 等无效日历日期被拒绝（不自动进位） |
  | `file:` / `folder:` | `folder: 方案` | 仅限文件或仅限目录；两者同时出现为冲突 → 0 命中；`size:` 与 `folder:` 同理 |
  | `in:` | `in:"/abs/dir"` | 限定结果位于指定绝对目录（含子孙，按路径段前缀匹配）；通常由左侧已索引目录/范围胶囊自动写入 query，也可手打；多个 `in:` 取交集，无公共路径前缀（含 `/rootA` 与 `/rootAB` 这类非段边界前缀）→ 0 命中 |
  | `dir/name` | `docs/report`、`src\index` | 路径段过滤：前段匹配父目录路径，末段匹配文件名 |
  | `'keyword` | `'report` | 强制严格字面匹配（关闭拼音与相似结果） |
- **容错规则**：无法识别的 `xxx:` 原样作为普通文件名词处理，绝不报错或静默吞字；双引号包裹的词（如 `"due date"`）保留内部空格。
- **同键筛选语义（P2-08）**：`size:` / `dm:` / `in:` 重复出现时取**交集**而非后写覆盖；`type:` 内多值为并集；`file:`+`folder:`、`size:`+`folder:`、反向区间、空交集（`size:`/`dm:`/`in:`）一律短路为 0 命中（`ParsedQuery::impossible`）。
- **元数据未确认条目处理**：当存在 `size:` 或 `dm:` 过滤且部分文件阶段二尚未校准（`verified == false`）时，仅对已有有效值或已校准条目做区间判断，并在结果中返回 `calibrating` 状态供前端提示（避免误判全部为 0）。

#### 2.2 双向统一单数据源与内联 Token 搜索框（ArkTS `domain` + `components`）
- **状态模型（单数据源）**：
  ```ts
  // 决策契约：domain/QueryTokens.ets 核心状态形状
  export interface QueryToken {
    readonly id: string;         // 稳定键，如 "ext:pdf;docx" / "size:>10mb" / "dm:7d"
    readonly facet: 'ext' | 'type' | 'size' | 'dm' | 'kind';
    readonly raw: string;        // 规范化语法原串，直接拼入发给 Rust 的 query
    readonly label: string;      // 面向用户的中文短标签，如 "后缀: pdf, docx"、"大小: > 10 MB"、"近 7 天"
  }
  ```
- **统一视觉外框方案（规避 ArkUI IME 冲突）**：
  - 搜索栏外层为统一圆角边框容器（聚焦时高亮边框）：
    - 左侧独立 `Row` 渲染已提交的 `QueryToken[]` 胶囊（每个带 `×` 按钮）；当胶囊总宽 + 保留输入宽度（≥100vp）超出容器宽时，自动折叠为单个计数胶囊（如 `3 个条件 ×`，悬停 tooltip 展示全部条件）。
    - 右侧紧贴无边框 `TextInput`（`layoutWeight(1)`）。
  - **自动转 Token 规则**：仅当 `TextInput` 非 IME 组合态且检测到用户敲入尾部空格时，调用 `domain/QueryTokens.extractCompletedTokens(text)` 将已输入完成的合法语法词提取为 `QueryToken`，剩余未完成文本留在 `TextInput`。
  - **键盘删除**：当 `TextInput` 文本为空（或光标在索引 0 且无选区）按 `Backspace` 时，弹出最后一个 `QueryToken`；按 `Esc` 按「关闭弹层/动作菜单 → 清空多选 → 清空关键词 → 弹出 Token → 清除目录范围 → 失焦」逐级收敛（工作台焦点与输入框内一致）。
  - **与现有 UI 双向同步**：
    - 点击左侧 `SearchSidebar` 分类、现有 `SearchFilterBar` 快捷后缀胶囊、以及新增的「大小 / 修改时间」快捷筛选弹窗，均统一读写 `QueryToken[]`（或对应 facet），杜绝幽灵过滤。
    - 精简 `SearchFilterBar`：保留高频后缀快捷切换 + 新增紧凑「大小」「时间」快捷筛选入口 + 排序/数量菜单，整体视觉保持克制轻盈。

#### 2.3 跳字模糊匹配与「相似结果」按需折叠行
- **Rust 侧双通道查询模式**：`SearchMode = Primary (字面 + 拼音) | SimilarOnly (跳字子序列模糊，排除已在 Primary 命中的条目)`。
- **跳字模糊评分器**：洁净室实现轻量 UTF-8/ASCII 大小写不敏感子序列匹配器（连续匹配加权、词首/分隔符后匹配加权、驼峰边界加权、间隙扣分），同样走 `char_mask` 预过滤 + 唯一名去重池。
- **前端折叠行状态机（`domain/SimilarListModel.ets`）**：
  - 行状态：`Hidden`（无文件名词或 `'exact` 模式） | `Collapsed`（默认，位于主结果末尾，不触发模糊计算） | `Expanded`（用户点击/回车展开，触发 `SimilarOnly` 请求） | `AutoFallback`（主结果为 0 时自动触发 `SimilarOnly`，展示“未找到完全匹配，以下为相似结果”温和提示）。
  - 列表索引映射与键盘导航：`ResultList` 将该折叠行映射为虚拟列表中的一个特殊行类型，`↑/↓` 可停靠其上，`Enter`/`Space` 切换展开/收起，且**不计入主命中数统计、不可右键打开**。
  - 状态机细则（`SimilarListModel`，P3-03）：`AutoFallback` 为只读提示（无 chevron、`isHeaderInteractive=false`，`nextStateOnToggle` 返回原态）；`resolveAfterFetch(autoFallback, hitCount)` 保证 0 命中时 `auto_fallback → hidden`、手动展开 `expanded → collapsed`（不再空展开）；`resolveAfterPrimary` 在主结果为 0 时乐观进入 `auto_fallback` 占位，用户新查询收敛旧展开态为 `collapsed`，后台刷新保留 `expanded`。

---

### 3. Milestone 3（P2）：异步非阻塞搜索、递增收窄与 Overlay 增量层

#### 3.1 异步搜索 + 分块取消 + 递增收窄
- **N-API 异步化**：
  - `searchAsync(query, typeMask, limit, sortField, sortAsc, exts?, mode?, utcOffsetSec?, searchSeq?, searchLane?): Promise<SearchResult>` 基于 `napi_ohos::Task`（`AsyncTask`）在独立计算线程池执行，彻底释放 ArkUI 主线程。
  - 请求携带单调递增 `searchSeq: number`、当前本地时区偏移 `utcOffsetSec: number`（用于 `dm:` 解析）与取消泳道 `searchLane`（`0` = 主窗，`1` = 快搜）；Rust 的取消水位线按 lane 隔离，主窗与快搜的在途请求互不取消（P2-02）。
  - `SearchResult` 必须字段：`hits / totalMatched / truncated / count / scanning / calibrating / seq / cancelled`（`seq`/`cancelled`/`calibrating` 不再可选）；`EngineStatus` 必须字段包含 `error`（最近一次扫描错误摘要）与 `failedCount`（失败计数）；`hydratePaths` 返回的 `FileMeta` 包含 `notFound`（ENOENT）。失败时 Promise reject（`SearchRepository.searchAsync` 向上抛错并保留旧结果/提示），不得伪造「成功空结果」。
- **分块取消（Chunked Cancellation）**：
  - `SearchEngine` 按 lane 持有活跃搜索的 `latest_seq: AtomicU64` 与取消标志；并行扫描按 **16,384 条** 为块动态领取，每块开始前检查 `my_seq != latest_seq`，一旦有新请求到达，旧搜索在微秒级提前退出。
- **输入递增收窄缓存（`NarrowCache`）**：
  - 缓存最近一次可收窄纯文本查询的 `(Weak<IndexStore>, query_text, mode, matched_doc_ids: Arc<Vec<u32>>)`。
  - 当新查询以旧查询为前缀且不含复杂改写符号（且索引未换代）时，直接在 `matched_doc_ids` 子集内过滤，跳过 99% 以上无关条目。
  - 限制单次缓存上限（如 10 万 ID）与最小词长（ASCII ≥ 3 字符或含非 ASCII），避免单字母查询缓存过大。
- **ArkTS 无闪烁过渡（Stale-while-revalidate）**：
  - 输入防抖从 120ms 降至 **20ms**。
  - 新请求发出期间保留当前 `ResultItem[]` 列表不清空，仅在收到 `response.seq === latestSeq && !response.cancelled` 时通过现有 `ResultMerge` 增量差分更新；过期响应直接丢弃。
  - 本地失效操作（`clearResults`、删除条目、空范围、用户发起新查询）调用 `SearchSeqGate.invalidate()` 推进门禁但不发请求，任何在途旧响应都无法回填（P2-03）。
  - 扫描状态额外提供 `error` / `failedCount`：顶栏在失败/部分失败时显示「扫描失败 / 未索引 N 项」并提供重试；`getStatus` 连续异常时 VM 进入失败态并停止轮询，不永卡「扫描中」（P2-13）。

#### 3.2 Overlay 增量变更层与浅层目录监听
- **Rust `Overlay` 结构**：
  - 维护 `added: FxHashMap<String, OverlayEntry>`、`removed: FxHashMap<String, u64>`（精确路径 tombstone → seq）、`removed_dirs: Vec<(String, u64)>`（目录前缀 tombstone → seq）与单调递增 `seq: u64`；新增索引只清除自身路径的 tombstone，不会清除祖先目录 tombstone（删除后重建同名目录不会复活旧子孙）。
  - **水合联动**：当 `hydratePaths` 遇到 `ENOENT`（文件已从磁盘删除）时，除标记 `failed` 外，返回 `FileMeta.notFound=true`，同时向 `Overlay` 记录 `removed`（目录条目记录 `removed_dir`），后续搜索自动过滤该已删条目及其子树；VM 据 `notFound` 本地摘除行/子树并安排一次重查与 Treemap 失效（P2-05/P2-14）。
  - **单目录局部刷新接口**：`refreshDir(dirPath: string): Promise<boolean>`，仅对该目录执行一次 `readdir + stat`，把差异写入 `Overlay`（缺失的子目录按目录 tombstone 处理）；`removed` 以 seq 保留、换代时按 `prune_before` 清理。
  - **查询合并**：搜索返回前，过滤 `Overlay.removed` 精确路径与 `removed_dirs` 前缀下的路径，并对 `Overlay.added` 执行同一套查询/排序逻辑后与主索引 Top-K 归并去重。
  - **换代自动裁剪**：后台全量扫描开始前记录 `start_seq = overlay.seq()`，扫描完成发布新 `IndexStore` 时调用 `overlay.prune_before(start_seq)`，丢弃已被新索引吸收的旧变更、保留扫描期间新发生的变更。
- **HarmonyOS 浅层 Watcher 钩子（ArkTS `data/service/RootWatcherService.ets`）**：
  - 仅对用户已勾选的顶层高频目录（最多 8 个目录，如 Desktop / Documents / Download）按需挂载非递归 `fileIo.createWatcher`，监听 `IN_CLOSE_WRITE | IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO`（`IN_CLOSE_WRITE` 捕获 `hmdfs` 下跨进程写入/复制关闭后的落盘事件）；事件经 300ms 合并防抖后调用 `refreshDir(dir)`。
  - 若系统权限或 watcher 数量受限导致挂载失败，记录 `warn` 日志（不输出用户路径）并降级为纯手动刷新 + 水合增量，不影响主功能。

---

## Testing Decisions

### 测试原则
- **只测外部可观测行为，不测私有实现细节**（不锁死内部数组布局或私有函数名，确保重构自由度）。
- **严控测试接缝数量**：复用项目现有的**两套零模拟器护栏接缝**，不引入第三套测试框架：
  1. **Rust 引擎黑盒接缝**（`cargo test --manifest-path native/Cargo.toml`）
  2. **ArkTS Domain 纯逻辑护栏接缝**（`node tools/domain-guard/run.mjs`）

### 各里程碑测试覆盖清单

1. **Rust 引擎黑盒测试（复用现有 `native/src/*.rs` 内联 `#[cfg(test)]` 范式）**：
   - **拼音与高亮（M1）**：全拼命中、首字母命中、多音字（如 `银行`、`重庆`、`着陆`）多读音命中与高亮、中英混搜（`2026 bg`）、纯 ASCII 零误判、音节/汉字边界起点的子串语义（`hang` 不命中「长沙」、`an` 不命中「项目」，`an` 命中「西安」）、UTF-16 高亮区间精准对齐中文与 Emoji、字面命中得分严格高于拼音命中。
   - **相关度排序与 Frecency（M1）**：`Exact > Prefix > Contains > Pinyin` 分层不变量验证（即使 Frecency 极高也不得越级）；14 天半衰期衰减、30 秒重复去重、500 条容量淘汰、禁用开关与清空行为、JSON 损坏容错。
   - **统一查询语法与模糊匹配（M2）**：`ext:` / `*.` / `type:` / `size:` / `dm:`（含中文时间词、时区边界、无效日历日期拒绝）/ `file:` / `folder:` / `in:` / `dir/name` / `'exact` / 引号含空格 / 未知 `foo:` 退化为文件名词；同键 `size:`/`dm:`/`in:` 交集、`file:`+`folder:` 与 `size:`+`folder:` 冲突、反向区间/无公共前缀 `in:` 短路为空；`SimilarOnly` 严格排除已在 `Primary` 命中的条目。
   - **异步取消、收窄与 Overlay（M3）**：递增收窄结果与全量扫描结果 **100% 一致性属性测试**；取消令牌在分块边界中止；Overlay 增/删/覆盖合并、水合 `ENOENT` 自动隐藏、`prune_before(seq)` 并发换代不丢新变更。
   - **性能与内存回归基准**：构造 20 万条合成索引，断言构建后内存增量 ≤ +5 MB，常见查询 P95 耗时 ≤ 5 ms（收窄查询 ≤ 1 ms）。

2. **ArkTS Domain 护栏测试（复用 `tools/domain-guard/cases/*.test.ts` 范式）**：
   - **查询语法与内联 Token 双向同步（M2）**：输入带空格语法自动提取 Token、IME 组合态不提前提取、点击/移除 UI 筛选器与 Token 同步、窄窗宽度不足自动折叠计数胶囊、退格与 `Esc` 分层清除逻辑。
   - **相似结果折叠行状态机（M2）**：`Hidden / Collapsed / Expanded / AutoFallback` 状态流转、虚拟行下标 ↔ 真实命中下标映射、键盘 `↑/↓/Enter/Space` 在折叠行上的导航与展开行为。
   - **Stale-while-revalidate 序号门禁（M3）**：乱序响应丢弃、查询进行中保留旧列表、切换查询词重置相似行展开状态。

---

## Out of Scope

以下内容明确不在本 Spec 范围内，实现时严禁越界：
- ❌ **文件内容全文检索（`content:` 扫描 PDF/Office/文本内部正文）**：涉及大文件 I/O 与多格式解析器，留待后续独立 Spec。
- ❌ **全盘递归 `createWatcher`**：受限于 HarmonyOS / Linux inotify watch 数量与沙箱限制，严禁对深层子树递归挂 watcher。
- 📌 **应用内删除（已实现，范围限定）**：主工作台与全局快搜支持「移入回收站」（二次确认后调用 `FileManagerServiceKit.deleteToTrash`，并同步本地索引/Overlay 与 Treemap 失效）；Treemap 空间分布仍为只读分析视图，不提供删除或复制文件动作。**重命名 / 移动 / 批量清理 / 永久删除仍不在范围内**（不膨胀为全功能文件管理器）。
- ✅ **双文件 `mmap` 零拷贝快照**：已另行落地，见 `docs/SPEC-MMAP-INDEX-V4.md`（本 Spec 的 M3 交付时点仍为前缀压缩快照）。
- ✅ **全局系统热键唤起与常驻后台隐藏**：已另行落地并由 `docs/SPEC-QUICK-LAUNCHER.md` 规格约束（默认 `Alt + Q`，托盘常驻，预设-only 选键）。

---

## Further Notes

1. **给 Hydrogen 执行方的实施节奏建议**：
   - 严格按 **M1 → M2 → M3** 顺序交付。每完成一个里程碑，必须跑通 `cargo test` + `node tools/domain-guard/run.mjs` + `native/build-ohos.sh` 交叉编译验证，并更新 `docs/GLOSSARY.md` 中受影响的术语口径，再进入下一里程碑。
2. **N-API 向后兼容策略**：
   - M1/M2 可先通过扩展参数对象（`SearchOptions`）保持与现有桥接层平滑演进；M3 引入 `searchAsync` 时，保留同步 `search` 供单元测试与平滑迁移，待 ArkTS `SearchViewModel` 完全切至异步管道后再清理冗余同步路径。
3. **体验超越标杆的关键细节检查单（Acceptance Polish）**：
   - 拼音命中高亮必须落在原汉字上，不能漏高亮或错位半个 Emoji；
   - 中文输入法打字过程中绝不出现光标跳动或半截拼音被误转 Token；
   - 快速连续打字时列表绝不闪白或跳回旧结果；
   - 20 万级索引内存不膨胀、滚动与缩放保持满帧流畅。
