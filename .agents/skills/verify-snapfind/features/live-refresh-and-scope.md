# Live Refresh & Scope

SnapFind detects newly created or deleted files in top-level watched directories (such as Desktop, Documents, Download) without a full disk rescan, combining shallow watchers with throttled focus/foreground refresh.

## Sub-features

- `live-desktop-create` surfaces a newly created file in Desktop after returning focus to SnapFind.
- `live-desktop-delete` removes a deleted Desktop file from search results after focus refresh.
- `manual-rescan` triggers a full namespace + metadata rescan via `acc:重新扫描索引`.

## How to get to it (user POV)

- Copy or create a file on Desktop outside SnapFind, then click back into SnapFind's search box.
- Or click the rescan pill (`acc:重新扫描索引`).

## Driving it with emu-control

Preconditions:

- `Desktop` is included in SnapFind's authorized scan roots.

- **Seed a new Desktop file.** Run `node $EMU seed-file Desktop/verify_live_ping.txt`.
- **Trigger focus refresh and search.** Click outside (`node $EMU click id:workspace_focus_anchor`), then click and type into search (`node $EMU type id:main_search_input verify_live_ping`). Layout lists `verify_live_ping.txt`.
- **Delete the file and verify removal.** Run `node $EMU rm-file Desktop/verify_live_ping.txt`, wait 1.6s (past the 1.5s focus-refresh throttle), click `id:workspace_focus_anchor`, then click `id:main_search_input`. Layout no longer lists `verify_live_ping.txt`.
- **Proof.** Capture screenshots before and after deletion under `fileSearch_ohos/.verify-artifacts/live-refresh/`.

## Gotchas

- On HarmonyOS 2in1 emulator, Desktop maps to `/storage/media/100/local/files/Docs/Desktop` (not `/storage/Users/currentUser/Desktop`).
- `refreshAllNow()` has a 1.5s cooldown; wait > 1.5s between consecutive focus-triggered refreshes in automated tests.
