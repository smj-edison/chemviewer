# 03: Console panel and core commands

**What to build:** End-to-end GUI tracer bullet: the floating ImGui **Console** panel (`View > Console`, `` ` `` shortcut, remembered open state and `Verbose` toggle, scrollable log, single/multi-line input with Up/Down history, `Copy`, `Clear`, `Stop` while running, and interpreter status/picker when unavailable), UI-thread inbox drain with immediate SDL user-event wakeup, and the first vertical slice of commands wired through the shared dispatcher (`select`, `deselect`, `clear_selection`, `select_molecule`, `select_all`, `cut_bond`, `restore_cuts`, `goto`, `play`, `pause`, `fps`, `loop`, `interpolate`, `lock_rotation`, `undo`, `redo`).

**Blocked by:** 01: Command schema and console log, 02: CPython Stable ABI runtime and worker thread

**Status:** resolved

- [x] Floating Console panel opens via `View > Console` and `` ` ``, participates in `cover()` so `Fit` accounts for it, and remembers open state and `Verbose` flag
- [x] UI actions for selection, cuts, navigation, playback, and undo/redo execute through the shared `Command` dispatcher on the UI thread (without touching Python/GIL) and echo `cv.<name>(...)` to the Console
- [x] Typing `cv.*` commands or arbitrary Python in the Console executes on the worker thread, wakes the UI loop immediately via SDL user event, drains through the exact same dispatcher, and renders output/errors in the Console
- [x] `TestApp` tests verify UI-action echoing, script-driven execution, undo/redo parity, and error/refusal reporting; headless screenshot + `--replay` verifies Console rendering with zero Vulkan validation errors

## Answer

Implemented the floating ImGui Console panel, SDL user-event wakeup, UI-thread inbox drain, and shared `Command` dispatcher for selection, cuts, navigation, playback, and undo/redo in `src/app/console.zig`, wired into `src/app/App.zig`, `src/app/timeline.zig`, and `src/main.zig`. Verified with `zig build test --error-style minimal` (including `TestApp` + CPython worker parity and failure-path tests) and headless `--replay` Vulkan screenshot (`renders/console/console-panel.png`) with zero Vulkan validation errors. Remaining commands and queries follow in Tickets `04`, `05`, and `06`.
