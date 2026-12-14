# Query Tokens & Quick Filters

Users enter structured filters (`ext:`, `*.`, `type:`, `size:`, `dm:`, `file:`, `folder:`) directly in the search box or via Size/Date filter menus, seeing completed filters render as removable inline pills.

## Sub-features

- `token-trailing-space` converts `ext:pdf ` into an inline pill `后缀: pdf` and filters results to PDFs.
- `token-start-insert` converts `ext:pdf ` inserted before existing text (e.g. `ext:pdf 方案`) into a pill while keeping `方案`.
- `token-quick-menu` syncs Size (`acc:按大小筛选`) and Date (`acc:按修改时间筛选`) menus into inline pills.
- `token-backspace-esc` pops the last pill on `Backspace` at empty/cursor-0 and clears text then pills on `Escape`.

## How to get to it (user POV)

- Type a filter keyword followed by a space inside `id:main_search_input`.
- Click `acc:按大小筛选` or `acc:按修改时间筛选` in the filter bar.

## Driving it with emu-control

Preconditions:

- Baseline seeded files exist and `id:main_search_input` is empty.

- **Extract inline token.** Run `node $EMU type id:main_search_input "ext:pdf "`. Layout shows `text:后缀: pdf` pill and only `.pdf` hits (e.g. `2026年度鸿蒙架构方案设计.pdf`), excluding `main.rs`.
- **Pop token with Backspace.** Run `node $EMU key Backspace`. `text:后缀: pdf` disappears from layout and non-PDF files return.
- **Quick filter menu.** Run `node $EMU click acc:按修改时间筛选`, then `node $EMU click text:今天`. Layout shows `text:时间: 今天` pill.
- **Clear via Esc.** Run `node $EMU key Escape`. `text:时间: 今天` pill is cleared.
- **Proof.** Capture screenshot and layout while the `后缀: pdf` pill is active under `fileSearch_ohos/.verify-artifacts/tokens/`.

## Gotchas

- **Chinese IME (`中`) hijacks `uitest uiInput inputText`**: Always run `node $EMU ime en` before typing ASCII syntax (`ext:pdf `, `size:>10mb `), and `node $EMU ime zh` only when testing Chinese IME behavior. `emu-control.mjs type` automatically sends an explicit `Space` keyEvent when the text ends with a space.
- Do not omit the trailing space in `"ext:pdf "` — without a space, the token intentionally remains plain editable text so users are not interrupted mid-typing.
