模拟器测试冷启动的时候,扫描完成# SnapFind (`fileSearch_ohos`) — Agent Navigation

Git root is `fileSearch_ohos/` (not the outer workspace folder).

## Toolchain & Verification
- **Run all gates before reporting done**: `bash tools/verify-all.sh` (Rust unit tests, `cargo check --lib` with project-crate warnings denied, `.so` freshness, `domain-guard`, N-API static contract check, and `hvigorw assembleHap`). Add `--native` when modifying `native/src/` to cross-compile `arm64-v8a` + `x86_64` `.so` (install + contract check are hard failures) before the remaining gates.
- On Windows PowerShell where `bash` is not on `PATH`, invoke via `"C:\Program Files\Git\bin\bash.exe" fileSearch_ohos/tools/verify-all.sh`. If Git Bash itself fails (e.g. `couldn't create signal pipe, Win32 error 5`), run the equivalent Node entry directly from `fileSearch_ohos/`: `node tools/verify-all.mjs [--native]`; native rebuild alone is `node tools/native-build.mjs`.
- `tools/domain-guard/run.mjs` builds only files registered in `tools/domain-guard/build.mjs` (`SEEDS`) and runs suites registered in `run.mjs` (`SUITES`). It now **hard-fails** if any `entry/src/main/ets/domain/*.ets` is unregistered, any seed is stale, any collected file imports `@kit.*`/`@ohos.*`/third-party or pure-layer-outside modules, or any runtime-exporting seed is not referenced by a case; `cases/*.test.ts` and `SUITES` must stay one-to-one.
- Node.js **≥ 22.18 or ≥ 23.6** is required (scripts use `import.meta.dirname` and native `.ts` import); verified on **v24.14.0**. Node 22.6–22.17 (and 23.0–23.5) need `--experimental-strip-types`.
- Windows HAP environment: if hvigor reports `ENOENT ... \.hvigor\project_caches\...\@ohos\hvigor\bin\hvigor.js`, set `HVIGOR_USER_HOME` to a workspace-local directory (e.g. `<workspace>/.tmp/hvigor-home`) before running `node tools/verify-all.mjs`; the verifier inherits it. On 2026-12-17 the full gate passed this way (`HAP BUILD SUCCESSFUL`, Rust 170 passed / 1 ignored, domain-guard 217/217).
- `verify-all` also compiles the `entry@ohosTest` test target so `entry/src/ohosTest` Hypium tests cannot drift from production APIs; executing tests still requires DevEco/device, and `entry/src/test/LocalUnit.test.ets` needs the DevEco Local Test runner. Automated assertions are Rust unit tests, domain-guard, N-API contract/selftest, `.so` freshness, and HAP build.
- `tools/contract-check.mjs` is the static N-API contract gate: `#[napi]` / `#[napi(js_name = "...")]` exports and `#[napi(object)]` fields in `native/src/napi_api.rs` must match `entry/src/main/cpp/types/libfilesearch/index.d.ts`, `native/dist/index.d.ts` and `SearchEngineBridge.ets` (names, required/optional, param count/name/type, full return types incl. `Result<T>` / `AsyncTask<Task>` via `impl Task::JsValue` / `Vec<T>`, required 64-bit byte counts as `string`, and bridge call argument order/values). `tools/contract-check.selftest.mjs` is its mutation self-test (wired into `verify-all`): return-type, swapped/omitted bridge args, and bare `#[napi]` fixtures must pass/fail as expected. Do not hand-wave drift as a warning.

## Context Pointers (Read On Demand)
- **Reviewing a diff or checking repo conventions**: read `CODING_STANDARDS.md`.
- **Verifying a feature on the HarmonyOS 2in1 emulator**: read `.agents/skills/verify-snapfind/SKILL.md` and its `features/README.md`.
- **Changing directory scope, permissions, or excludes**: read `docs/adr/ADR-001-directory-scope-and-permission.md`, `ADR-002-directory-tree-and-blacklist.md`, `ADR-003-default-excludes-and-conflict.md`.
- **Changing ArkUI navigation, V2 state, or result list rendering**: read `docs/adr/ADR-004-navigation-hds-and-v2.md` and `ADR-005-result-identity-and-incremental-updates.md`.
- **Using or adding domain terms**: read `docs/GLOSSARY.md`.
- **Checking search V2 / treemap specs**: read `docs/SPEC-SEARCH-V2.md` or `docs/SPEC-TREEMAP-VIEW.md`.
- **Changing global quick search, tray, or hotkeys**: read `docs/SPEC-QUICK-LAUNCHER.md` (hotkey selection is preset-only with `Alt + Q` first; no custom recorder in UI).
- **Changing permissions, persisted data, clipboard/file actions, or logging**: read and update `PRIVACY.md`; it is the user-facing inventory of actual permissions/data/behaviour.

## Hard Invariants
- **Strict ArkUI V2 only**: Always use V2 decorators (`@ComponentV2`, `@ObservedV2`, `@Local`, `@Param`, `@Once`, `@Event`, `@Trace`, `@Monitor`, `@Computed`, `@Provider`/`@Consumer`, `AppStorageV2`) and V2 advanced components (`AlertDialogV2`, `ConfirmDialogV2`, `LoadingDialogV2`, `PopupV2`, etc. via `promptAction.openCustomDialog`). Never introduce V1 decorators (`@Component`, `@State`, `@Prop`, `@Link`, `@Provide`/`@Consume`, `@Observed`, `@ObjectLink`, `@Watch`, `@CustomDialog`, `CustomDialogController`) or V1 advanced components unless there is an unavoidable platform limitation.
- Keep `entry/src/main/ets/domain/*.ets` pure TypeScript with zero `@kit.*` or `@ohos.*` imports, no `data/`/`viewmodel/`/`components/` imports, and register every domain file in `tools/domain-guard/build.mjs` (`SEEDS`) with test coverage in `run.mjs`. Service orchestration that needs Kit/data access lives in `entry/src/main/ets/data/service/` (e.g. `ScanRootManager.ets`).
- Pass all 64-bit byte counts across N-API as decimal `String` (never JS `BigInt` or `u64`); keep the generated/handwritten d.ts and bridge in lockstep with `#[napi]` (enforced by `tools/contract-check.mjs`).
- Do not promise completion sounds or other unimplemented feedback in docs/README; refresh feedback is visual only (and custom hotkey recording was removed in favour of presets).
- Maintain strict clean-room authorship; never copy code from AGPL/GPL projects.
