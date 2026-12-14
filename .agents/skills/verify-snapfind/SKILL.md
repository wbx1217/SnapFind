---
name: verify-snapfind
description: "Drive and verify the SnapFind HarmonyOS 2in1 desktop app on a live HarmonyOS emulator (install HAP, launch, interact via uitest layout handles, capture screenshots/hilog evidence, and tear down). Use after code review + fixes on any feature change in fileSearch_ohos to prove real end-to-end UI and native search behavior."
---

# Verify SnapFind on HarmonyOS 2in1 Emulator

End-to-end verification workflow for **SnapFind** (`com.pangyou.snapfind`, HarmonyOS 2in1 desktop app with Rust N-API search engine).

**Recommended post-feature loop**:
1. Run static & unit gates: `"C:\Program Files\Git\bin\bash.exe" fileSearch_ohos/tools/verify-all.sh` (add `--native` if `native/src/` changed).
2. Review diff against `CODING_STANDARDS.md` and fix defects before touching the emulator.
3. Run this skill on the connected HarmonyOS 2in1 emulator to prove real user behavior, then read the feature map in [`features/README.md`](features/README.md).

## Helper

All emulator commands go through the bundled Node helper (no npm dependencies):

```powershell
$EMU = "fileSearch_ohos/.agents/skills/verify-snapfind/scripts/emu-control.mjs"
node $EMU <subcommand> [args]
```

Supported subcommands: `doctor`, `install [hap]`, `launch`, `stop`, `layout [out.json]`, `click <selector>`, `ime <en|zh>`, `type <selector> <text>`, `key <Enter|Backspace|Escape|Down|Up|Space|Shift>`, `screenshot <out.png>`, `logs [out.txt]`, `seed-file <subpath>`, `rm-file <subpath>`.

**IME rule**: Always run `node $EMU ime en` **before** typing English, pinyin, or filter syntax (`ext:pdf `, `size:>10mb `). If you ever type English while Chinese IME (`zh`) is active, text stays uncommitted in `pinyinTextInput` until you press `Enter` (`node $EMU key Enter`), so prefer switching to `en` upfront. `ime <en|zh>` probes `:` (`:` = English, `：` = Chinese) in `main_search_input`, erases the probe, and toggles with `Shift` (`keyEvent 2047`) if needed.

Override `hdc` path via `HDC_BIN` if DevEco Studio is not at `D:\Program Files\Huawei\DevEco Studio`.

## Launch

1. Confirm the HarmonyOS 2in1 emulator is open in DevEco Studio and visible to `hdc`:
   ```powershell
   node $EMU doctor
   ```
2. Seed baseline emulator files if `desktopFileCount` is `0`:
   ```powershell
   & "C:\Program Files\Git\bin\bash.exe" fileSearch_ohos/native/populate-emulator-files.sh
   ```
3. Install the freshly signed HAP and launch cleanly:
   ```powershell
   node $EMU install
   node $EMU launch
   ```
   - `launch` force-stops any prior `com.pangyou.snapfind` process, clears `hilog`, starts `EntryAbility`, and waits until `id:main_search_input` (or the initial authorization button) renders in `uitest dumpLayout`.
   - **Ready** means `main_search_input` is visible and `needsAuth` is `false`. If `needsAuth` is `true`, grant personal directory permission once via the HarmonyOS system picker in the emulator window (system FilePicker dialogs are outside app automation scope).

## Doctor

Run before driving any feature or whenever UI looks stale:

```powershell
node $EMU doctor
```

Healthy output reports:
- `target`: non-empty (e.g. `127.0.0.1:5555`)
- `hapExists`: `true`
- `installed`: `true`
- `runningPid`: non-null PID after `launch`
- `searchInputVisible`: `true` and `needsAuth`: `false`

**Isolation**: HarmonyOS runs a single instance of `com.pangyou.snapfind` per emulator. Never drive the app concurrently from two agents; `launch` explicitly stops the previous instance first.

## Drive

Always prefer stable handles resolved from `uitest dumpLayout` over hardcoded coordinates:
- `id:main_search_input` — main search `TextInput`
- `id:workspace_focus_anchor` — focus sink outside inputs
- `acc:重新扫描索引` — trigger rescan
- `acc:按大小筛选` / `acc:按修改时间筛选` — Size / Date quick filter menus
- `acc:切换侧边栏` / `acc:切换预览面板` / `acc:管理索引范围` — layout and scope controls
- `text:<substring>` — match visible filenames, Token pill labels (e.g. `text:后缀: pdf`), or `text:相似结果`

Consult [`features/README.md`](features/README.md) and the matching feature file for exact step-by-step journeys.

## Evidence

Store proof artifacts under `fileSearch_ohos/.verify-artifacts/<run-id>/` (gitignored/scratch outside commits, never deleted by `stop` cleanup):
1. **Action + State**: capture layout text (`node $EMU layout <dir>/after.json`) and screenshot (`node $EMU screenshot <dir>/after.png`) showing the query, token pills/results, and SnapFind window.
2. **Runtime logs**: capture `node $EMU logs <dir>/hilog.txt` and verify zero `JsError` / `cppcrash` entries.
3. **Side effects**: for file-creation/deletion proofs, verify both the emulator filesystem (`seed-file`/`rm-file`) and the updated search result list.

## Cleanup

Tear down only the app instance and any scratch files created during the run — **never delete `.verify-artifacts/`**:

```powershell
node $EMU rm-file Desktop/<scratch-file>   # only if seeded during test
node $EMU stop
```
