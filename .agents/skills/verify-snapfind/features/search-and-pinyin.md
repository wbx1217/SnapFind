# Search & Chinese Pinyin

Users search indexed files by literal name, full Chinese pinyin, pinyin initials, or polyphonic readings, ranked by relevance and usage frequency.

## Sub-features

- `search-literal` matches English/Chinese substrings and highlights matched text.
- `search-pinyin-full` matches Chinese filenames via full pinyin (e.g. `baogao` → `2025年度总结报告.docx`).
- `search-pinyin-initials` matches Chinese filenames via initials (e.g. `bg` → `2025年度总结报告.docx`).
- `search-empty-clear` clears the query and restores default recent-modified ordering.

## How to get to it (user POV)

- Click the top-center search box (`id:main_search_input`) and type a query.
- Press `Ctrl+F` / `Ctrl+K` from anywhere in the main window to focus the search box.

## Driving it with emu-control

Preconditions:

- `node $EMU doctor` reports `searchInputVisible: true`, `needsAuth: false`, and `desktopFileCount > 0`.
- Seeded files include `2026年度鸿蒙架构方案设计.pdf`, `2025年度总结报告.docx`, and `main.rs`.

- **Literal search.** Type `main.rs` into the search box. Run `node $EMU type id:main_search_input main.rs`. Layout (`node $EMU layout`) lists `main.rs` as the top hit.
- **Clear search.** Press `Escape`. Run `node $EMU key Escape`. Search input clears and default listing returns.
- **Full pinyin search.** Type `baogao`. Run `node $EMU type id:main_search_input baogao`. Layout lists `2025年度总结报告.docx`.
- **Pinyin initials search.** Press `Escape`, then run `node $EMU type id:main_search_input fangan`. Layout lists `2026年度鸿蒙架构方案设计.pdf` and `鸿蒙文件搜索技术方案.pdf`.
- **Proof.** Capture `node $EMU layout fileSearch_ohos/.verify-artifacts/search/layout.json`, `node $EMU screenshot fileSearch_ohos/.verify-artifacts/search/pinyin.png`, and `node $EMU logs fileSearch_ohos/.verify-artifacts/search/hilog.txt`.

## Gotchas

- `uitest uiInput inputText` appends to existing text unless the input was cleared first with `Escape`.
- Wait ~300 ms after typing before dumping layout so the 20 ms debounce + async Rust search settles.
