# Similar Results

When searching with plain terms, SnapFind offers a collapsible Similar Results panel for subsequence fuzzy matches that strictly exclude primary hits, auto-expanding when primary hits are zero and staying hidden in `'exact` mode.

## Sub-features

- `similar-collapsed` shows a collapsed `相似结果` header below primary hits and expands on click or Enter.
- `similar-auto-fallback` auto-expands when primary hits are `0` for a fuzzy-matchable query (e.g. `mnrs` → `main.rs`).
- `similar-strict-suppress` hides Similar Results when prefixed with `'` (e.g. `'mnrs`).

## How to get to it (user POV)

- Type a query with typos or skipped letters into `id:main_search_input`.
- Click `text:相似结果` at the bottom of the result pane, or press `Down` until focused then `Enter`.

## Driving it with emu-control

Preconditions:

- Baseline seeded files include `main.rs` and `README.md`; search box is empty.

- **Auto-fallback on zero primary hits.** Run `node $EMU type id:main_search_input mnrs`. Layout displays `未找到完全匹配，以下为相似结果` and lists `main.rs`.
- **Strict literal suppression.** Run `node $EMU key Escape`, then `node $EMU type id:main_search_input "'mnrs"`. Layout shows empty state with no `相似结果` section.
- **Collapsed section with primary hits.** Run `node $EMU key Escape`, then `node $EMU type id:main_search_input main`. Layout shows `main.rs` in primary results and collapsed `相似结果（点击或按回车展开）` below.
- **Proof.** Capture layout and screenshot of the auto-fallback state under `fileSearch_ohos/.verify-artifacts/similar/`.

## Gotchas

- Queries containing only filter tokens (e.g. `ext:pdf `) intentionally hide Similar Results because there is no filename term to fuzzy-match.
