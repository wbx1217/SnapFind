# Coding Standards (Review Reference)

Consult this document during code review. Compiler-checked rules (ArkTS strict typing, Rust borrows/warnings, `domain-guard`, `hvigorw assembleHap`) are enforced by `tools/verify-all.sh` and are omitted here.

## 1. Rust Search Engine (`native/src/`)
- **Preserve rank & filter semantics across merges**: When merging incremental `Overlay` hits with main-index hits, retain each main hit's `(MatchClass, score)` rather than re-scoring with a fallback constant.
- **Empty filter intersections return empty**: When combining multiple filter sources (e.g. UI `extFilter` and query `ext:`), a non-empty × non-empty empty intersection must short-circuit to zero hits — never fall through as "no filter".
- **Keep original token order for classification**: Sorting tokens by length for fast substring rejection is fine, but pass original query order to `classify_primary` (`Exact` / `Prefix` on first token) and fuzzy scorers.
- **Narrowing must avoid full-pool scans**: When `opts.within` holds a small candidate subset, evaluate only the distinct `name_id`s present in `within` instead of allocating/scanning the full `unique_names` pool.
- **Avoid redundant syscalls & disk writes**: Inspect `io::ErrorKind::NotFound` from a single `symlink_metadata` call; skip scheduling disk writes when a setter receives the already-active value.

## 2. N-API & Data Layer (`native/src/napi_api.rs`, `entry/src/main/ets/data/`)
- **Non-blocking search on UI**: All interactive searches (primary and similar-results) run via `SearchRepository.searchAsync` with a monotonic sequence gate (`SearchSeqGate`). Reserve synchronous `search` for non-interactive/test paths.
- **Single error boundary**: Route native calls through `SearchRepository` (or a `try/catch`-wrapped helper in services) so native errors never leak unhandled into UI event handlers.
- **Keep `index.d.ts` in lockstep**: Every `#[napi]` export added to `napi_api.rs` must appear in `entry/src/main/cpp/types/libfilesearch/index.d.ts` with decimal `string` for 64-bit byte counts.

## 3. ArkUI V2 & Interaction (`entry/src/main/ets/viewmodel/`, `components/`, `pages/`)
- **Strict V2-only components & decorators**: The entire project is strictly V2. Always use V2 decorators (`@ComponentV2`, `@ObservedV2`, `@Local`, `@Param`, `@Event`, `@Trace`, `@Monitor`, `@Computed`, `AppStorageV2`) and V2 advanced components (`AlertDialogV2` + `AdvancedDialogV2Button`, `ConfirmDialogV2`, `PopupV2`, etc. with `promptAction.openCustomDialog`). Do not mix in V1 decorators (`@Component`, `@State`, `@Prop`, `@Link`, `@Observed`, `@ObjectLink`, `@Watch`, `@CustomDialog`, `CustomDialogController`) or V1 advanced components (`AlertDialog`, `ConfirmDialog`, `Chip`, `SegmentButton`, etc.) unless an unavoidable platform gap forces it (and document why).
- **ADR-005 single `Repeat` per `List`**: A `List` containing `Repeat(...).virtualScroll()` must not also contain sibling `ListItem` or `ForEach` blocks. Place auxiliary sections (e.g. collapsible Similar Results) outside the primary `Repeat` `List`.
- **Reactive fields in `@ComponentV2` / `@ObservedV2`**: Any field read in `build()` and mutated in callbacks (`onFocus`, `onBlur`, `onClick`, async `.then`) must be `@Local` (in components) or `@Trace` (in ViewModels).
- **Cursor-agnostic text & focus handling**:
  - Inline token extraction must handle mid-string / start-of-string insertion (any atom followed by whitespace), while leaving an unfinished trailing atom intact and respecting IME composition (`previewText`).
  - Mouse selection (`selectItem`), query clear (`clearResults`), and `Esc` must reset auxiliary keyboard focus states (e.g. `similarFocused`) and stale secondary lists.
- **Reuse domain models**: When a pure domain model (`SimilarListModel`, `QueryTokens`, `SearchSeqGate`) defines state transitions or row mapping, call it from `SearchViewModel` instead of re-implementing the logic inline.
- **Concise filter & menu copy (no parentheses)**: Keep dropdown options and inline token labels ultra-concise with zero parenthetical explanations (e.g. `不限`, `空文件`, `< 1 MB`, `1 ~ 10 MB`, `> 1 GB`, `常用优先` — never `较小 (1 ~ 10 MB)` or `空文件 (0 B)`).
- **Checkmark selection in dropdown menus**: Indicate active `MenuItem` options with a right-side `checkmark` (`symbolEndIcon`) rather than full-row blue `.selected(true)` background fills.
- **Separate Filters from View Controls**: Visually separate multi-color filter icon buttons (`大小` / `时间`, with hover tooltip & active highlight) from view controls (`排序` / `显示数量`) with a vertical divider.

## 4. HarmonyOS PC Platform (`hmdfs` / 2in1)
- **Do not rely solely on `fileIo.createWatcher` on `hmdfs`**: Cross-process copies (e.g. to Desktop) may drop inotify events while unfocused. Prioritize user directories (`sortScanRoots`: Desktop, Documents, Download), include `IN_CLOSE_WRITE`, and trigger throttled async shallow refreshes on `onPageShow` and search-box `onFocus`.
- **Log degraded platform paths at `warn` or `info`**: Never silently swallow watcher or system-service failures at `debug` level.
