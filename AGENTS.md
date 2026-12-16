# SnapFind (`fileSearch_ohos`) — Agent Navigation

Git root is `fileSearch_ohos/` (not the outer workspace folder).

## Toolchain & Verification
- **Run all gates before reporting done**: `bash tools/verify-all.sh` (Rust unit tests, `cargo check --lib`, `domain-guard`, and `hvigorw assembleHap`). Add `--native` when modifying `native/src/` to cross-compile `arm64-v8a` + `x86_64` `.so` first.
- On Windows PowerShell where `bash` is not on `PATH`, invoke via `"C:\Program Files\Git\bin\bash.exe" fileSearch_ohos/tools/verify-all.sh`.
- `tools/domain-guard/run.mjs` only tests `.ets` files registered in `tools/domain-guard/build.mjs` (`SEEDS`) and suites registered in `run.mjs` (`SUITES`).

## Context Pointers (Read On Demand)
- **Reviewing a diff or checking repo conventions**: read `CODING_STANDARDS.md`.
- **Verifying a feature on the HarmonyOS 2in1 emulator**: read `.agents/skills/verify-snapfind/SKILL.md` and its `features/README.md`.
- **Changing directory scope, permissions, or excludes**: read `docs/adr/ADR-001-directory-scope-and-permission.md`, `ADR-002-directory-tree-and-blacklist.md`, `ADR-003-default-excludes-and-conflict.md`.
- **Changing ArkUI navigation, V2 state, or result list rendering**: read `docs/adr/ADR-004-navigation-hds-and-v2.md` and `ADR-005-result-identity-and-incremental-updates.md`.
- **Using or adding domain terms**: read `docs/GLOSSARY.md`.
- **Checking search V2 / treemap specs**: read `docs/SPEC-SEARCH-V2.md` or `docs/SPEC-TREEMAP-VIEW.md`.

## Hard Invariants
- **Strict ArkUI V2 only**: Always use V2 decorators (`@ComponentV2`, `@ObservedV2`, `@Local`, `@Param`, `@Once`, `@Event`, `@Trace`, `@Monitor`, `@Computed`, `@Provider`/`@Consumer`, `AppStorageV2`) and V2 advanced components (`AlertDialogV2`, `ConfirmDialogV2`, `LoadingDialogV2`, `PopupV2`, etc. via `promptAction.openCustomDialog`). Never introduce V1 decorators (`@Component`, `@State`, `@Prop`, `@Link`, `@Provide`/`@Consume`, `@Observed`, `@ObjectLink`, `@Watch`, `@CustomDialog`, `CustomDialogController`) or V1 advanced components unless there is an unavoidable platform limitation.
- Keep `entry/src/main/ets/domain/*.ets` pure TypeScript with zero `@kit.*` or `@ohos.*` imports.
- Pass all 64-bit byte counts across N-API as decimal `String` (never JS `BigInt` or `u64`).
- Maintain strict clean-room authorship; never copy code from AGPL/GPL projects.
