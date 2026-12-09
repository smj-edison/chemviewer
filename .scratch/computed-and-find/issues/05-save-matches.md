# 05: Save matching frames (XYZ & .traj)

**What to build:** Allow users and scripts to export only the frames matching the active Find filter as XYZ or ASE `.traj` through the existing streaming atomic save pipeline — via **Save matches...** in the Find panel, `File > Save matching frames...`, and `cv.save(path, what="matches")`.

**Blocked by:** 04 (Find frames, timeline match ticks, stepping, & filtered lane stats)

**Status:** resolved

- [x] The streaming save state machine supports saving an explicit list of matching frame indices (applying edits from the edit session and omitting energy on edited frames per D32, just like range/all saves) to both XYZ and ASE `.traj`.
- [x] **Save matches...** button in the Find panel and `File > Save matching frames...` in the File menu open the save dialog (enabled when at least one match exists) and write only matching frames in frame order.
- [x] `cv.save(path, what="matches")` is wired into the `Command` schema (`SaveWhat.matches`), strictly errors when no matches exist, waits for the atomic save to finish, and echoes from the UI.
- [x] Unit and `TestApp` + CPython tests verify saving matching frames to both `.xyz` and `.traj` (frame count, edited coordinates, preserved order, strict error when empty) and exhaustive `Command` round-trip passes.

## Answer

Implemented in `bb51f47`: added `What.matches` to `src/saving.zig` (validating non-empty and in-bounds indices, applying `EditSession` edits, omitting energy on edited frames per D32, streaming atomically to `.xyz` and ASE `.traj`), added `SaveWhat.matches` to `src/commands.zig`, wired `cv.save(..., what="matches")` in `src/app/console.zig`, added **Save matches...** in `src/app/find.zig`, and added `File > Save matching frames...` + owned dialog match snapshot lifecycle in `src/app/App.zig`.

TDD tests seen failing before passing: `src/saving.zig` `What.matches` unit test (`no field named 'matches'`), `SaveWhat.matches` formatting & CPython round-trip tests, and `TestApp` Ticket 05 `.xyz`/`.traj`/dialog snapshot/empty-error test.
