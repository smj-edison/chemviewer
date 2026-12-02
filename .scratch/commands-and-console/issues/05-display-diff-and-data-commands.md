# 05: Display, diff, and data commands

**What to build:** Route remaining viewer controls through the shared `Command` dispatcher: diff (`diff_ref`, `clear_diff`, `ref_bonds`, `overlay`), display and camera (`style`, `theme`, `backdrop`, `atom_numbers`, `fit`, and verbose-only `orbit`, `pan`, `zoom`), and timeline/data (`mark_range`, `clear_range`, `attach_data`, `add_lane`, `set_axis`, `view_window`).

**Blocked by:** 03: Console panel and core commands

**Status:** resolved

- [x] Diff, display, timeline range, and data panel actions route through the shared dispatcher and echo runnable Python in the Console
- [x] Camera moves (`orbit`, `pan`, `zoom`) are never echoed when `Verbose` is off, and are echoed when `Verbose` is on; hover is never echoed
- [x] Calling each of these commands from Python updates the viewer identically to the UI and validates bad enum/variable names with clear Python exceptions
- [x] `TestApp` + CPython tests cover diff, display, range, data/lane/axis commands, and `Verbose` camera filtering

## Answer

Wired diff (`diff_ref`, `clear_diff`, `ref_bonds`, `overlay`), display/camera (`style`, `theme`, `backdrop`, `atom_numbers`, `fit`, `orbit`, `pan`, `zoom`), and timeline/data (`mark_range`, `clear_range`, `attach_data`, `add_lane`, `set_axis`, `view_window`) commands through `src/app/console.zig`, `src/app/App.zig`, `src/app/data.zig`, and `src/app/plot.zig`, with `Verbose` gating camera and intermediate gesture echoes. Verified with `TestApp` + CPython tests (`zig build test`).
