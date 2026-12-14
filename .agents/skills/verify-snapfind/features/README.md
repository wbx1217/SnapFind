# SnapFind Verification Map

Maintained source for verifying SnapFind's user-facing behavior on a HarmonyOS 2in1 emulator. Read this index before driving the app, then follow the matching feature file.

## Baseline preconditions

- HarmonyOS 2in1 emulator is running and `node $EMU doctor` shows a connected target, `hapExists: true`, `installed: true`, `searchInputVisible: true`, `needsAuth: false`.
- Baseline files are seeded via `bash fileSearch_ohos/native/populate-emulator-files.sh` (at least `2026年度鸿蒙架构方案设计.pdf`, `产品需求文档_v2.docx`, `main.rs`, `UI设计稿.png`).
- Fresh HAP has been installed (`node $EMU install`) and cleanly started (`node $EMU launch`).

## Driving conventions

- Resolve every UI target through `emu-control.mjs` handles (`id:`, `acc:`, `text:`), never hardcoded pixels.
- Clear the search box (`Escape` or `click` clear) between independent journeys.
- Remove any scratch files seeded on Desktop/Documents during cleanup, while keeping `.verify-artifacts/` intact.

## Proof and skip reporting

- Capture both layout dump (`layout`) and PNG screenshot (`screenshot`) for every proven journey, plus `logs` confirming zero `JsError`/`cppcrash`.
- If a precondition is unmet (e.g. `needsAuth: true` requiring manual FilePicker grant), report the exact unmet precondition rather than faking or skipping silently.

## Features

- [Search & Chinese Pinyin](./search-and-pinyin.md) — literal, full-pinyin, initial-pinyin, polyphonic matching, and relevance/frecency ordering.
- [Query Tokens & Quick Filters](./query-tokens-and-filters.md) — inline syntax pills (`ext:`, `size:`, `dm:`, `type:`), start-of-line insertion, Size/Date menus, and Backspace/Esc clearing.
- [Similar Results](./similar-results.md) — collapsible fuzzy fallback, strict exclusion of primary hits, auto-fallback on zero hits, and `'exact` suppression.
- [Live Refresh & Scope](./live-refresh-and-scope.md) — instant Desktop file creation/deletion pickup via Overlay + shallow refresh on focus, and manual rescan.
