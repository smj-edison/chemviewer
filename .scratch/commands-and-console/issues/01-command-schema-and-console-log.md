# 01: Command schema and console log

**What to build:** A pure-Zig headless **Command** schema defining every v1 user/script action with comptime-generated Python call formatting (`cv.<name>(...)`), a headless **Console** log buffer (storing echoed commands, user input, output, errors, ANSI SGR stripping, script copy export, and `Verbose` filtering), and settings persistence for `console_open`, `console_verbose`, and `python_path`.

**Blocked by:** None (can start immediately)

**Status:** resolved

- [x] Headless `Command` tagged union covers all v1 actions (file, navigation/playback, selection/cuts, editing, diff, display/camera, data/timeline) with typed parameter structs and verbose flag per command
- [x] Comptime-reflected `formatPython` produces valid, properly escaped Python (`cv.<name>(...)`) with 1-based atom/frame numbers for every variant, tested across all variants
- [x] Headless `Console` log stores typed entries (`command`, `input`, `output`, `error`), strips/handles ANSI SGR escape sequences cleanly, respects `Verbose` filtering, maintains input history, and exports echoed commands as a runnable Python script
- [x] `Settings` persists `console_open`, `console_verbose`, and `python_path` (omitting defaults when unchanged) with round-trip and failure-path tests
- [x] Pure Zig core (`src/root.zig`) remains free of C/GPU/dynamic-library dependencies and `zig build test --error-style minimal` passes

## Answer

Implemented the pure-Zig headless `Command` schema (`src/commands.zig`), headless `Console` log buffer with ANSI CSI/OSC stripping, history, `Verbose` filtering, and script export (`src/console.zig`), and `Settings` persistence for `console_open`, `console_verbose`, and `python_path` (`src/settings.zig`). All tests in `zig build test --error-style minimal` pass. Ticket `02` builds the CPython Stable ABI worker runtime and exhaustive CPython round-trip test on top of `Command`.
