# 04: Editing and file commands (with async settling)

**What to build:** Geometry editing commands (`set_distance`, `set_angle`, `set_dihedral`, `move`, `twist`, `rotate`, `delete`, `paste`, `revert_frame` — echoing on gesture commit, plus intermediate steps when `Verbose` is on) and file/streamed operations (`open`, `save`, `reload`, `close`, plus streamed `goto` settling) with parked async replies on the UI thread so Python calls wait cleanly without freezing the UI, show the real "Not saved yet" modal on unsaved edits (unless `discard=True`), and cancel cleanly on `Stop` or modal Cancel.

**Blocked by:** 03: Console panel and core commands

**Status:** resolved

- [x] Internal-coordinate edits, Alt-drag commits (`move`/`twist`/`rotate`), `delete`, `paste`, and `revert_frame` route through the dispatcher and echo runnable Python commands
- [x] `cv.goto(n)` on a streamed source parks the script reply until frame `n` finishes loading (or raises on unreadable frame), keeping the UI responsive while loading
- [x] `cv.save(path, what=..., frame=..., range=...)` runs through `Saving` with progress visible in the UI and replies once complete (supporting both XYZ and ASE `.traj`)
- [x] `cv.open`, `cv.reload`, `cv.close`, and `cv.paste(..., as_new=True)` trigger the "Not saved yet" modal when unsaved edits exist (raising on Cancel) unless `discard=True` is passed
- [x] `TestApp` + CPython worker tests cover geometry edits, undo parity, streamed `goto`, `save`, modal Cancel, `discard=True`, and `Stop` cancellation during parked waits

## Answer

Wired geometry editing (`set_distance`, `set_angle`, `set_dihedral`, `move`, `twist`, `rotate`, `delete`, `paste`, `revert_frame`) and file/streamed commands (`open`, `save`, `reload`, `close`, streamed `goto`) in `src/app/console.zig` and `src/app/App.zig`. Script calls that load streamed frames, run `Saving`, or hit the "Not saved yet" modal park on the UI thread without blocking rendering and cancel cleanly on `Stop` or modal Cancel. Verified with `TestApp` + CPython worker tests (`zig build test`).
