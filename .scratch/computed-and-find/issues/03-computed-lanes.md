# 03: Computed variables as timeline lanes, Data panel UI, & one-click Plot

**What to build:** Deliver end-to-end computed variables across the Data panel, measurement bar, timeline lanes, X-axis selector, Console, and Python API. Users can plot any selected 2/3/4-atom measurement in one click from the measurement bar, define custom Python expression variables in a **Computed** section of the Data panel (with `Insert selection` and `Copy expr` helpers), see results stream progressively into timeline lanes alongside attached sources, and drive the same feature synchronously from Python scripts.

**Blocked by:** 02 (Worker-side Frame object & embedded Python DSL scanner)

**Status:** resolved

- [x] Computed variables live in a **Computed** section of the Data panel with expression input, optional name (defaulting to the expression; duplicate names rejected strictly), `Insert selection` helper (when 2–4 atoms selected), progress `%` + `Stop` while scanning, inline error display, lane toggle, dots toggle, and Remove button; attached columns in Data panel also offer a `Copy expr` helper inserting `data("...", "...")`.
- [x] When Python is unavailable, the Computed section shows a clear inline notice with an **Open Console...** button.
- [x] Measurement bar shows a one-click **Plot** button when 2, 3, or 4 atoms are selected: creates and plots `d(i, j)` / `a(i, j, k)` / `t(i, j, k, l)` (or turns on its lane if that expression already exists without duplicating or erroring).
- [x] Computed variable lanes share the timeline's lane stack (resizable, collapsible, dot mode, `Fit scales` / `Reset scales`, value box at playhead, marked-range min/max, automatic `Å`/`°` units for simple `d`/`a`/`t`, and D32 stale dashed rendering when dynamically marked stale).
- [x] Monotonic computed variables are selectable in the timeline's X-axis dropdown alongside attached columns.
- [x] Editing, undoing, redoing, or reverting a frame re-evaluates active computed variables for that frame immediately (updating the curve, value box, pyramid, and stale state).
- [x] Shared `Command` + `cv.*` API implemented and echoed from UI: `cv.add_variable(expr, name=None, unit=None, plot=True)` (string or callable), `cv.remove_variable(name)`, `cv.variable_lane(name, on)`, `cv.variable_dots(name, on)`, plus read-only `cv.variables()` and `cv.variable_values(name)`; script calls wait synchronously for completion.
- [x] Exhaustive `Command` CPython round-trip test, `TestApp` + CPython tests, and headless screenshot verification with Vulkan validation pass cleanly.

## Answer

Implemented in `c0caae5` (merged in `02dedbb`, hardened in `f69a573`): added `src/app/computed.zig`, `Pyramid.updateAt` in `src/data/pyramid.zig`, one-click **Plot** in `src/app/measure.zig`, **Computed** section & `Copy expr` in `src/app/data.zig`, shared timeline lane & monotonic X-axis integration in `src/app/plot.zig` / `src/app/lanes.zig`, and `add_variable` / `remove_variable` / `variable_lane` / `variable_dots` / `variables` / `variable_values` in `src/commands.zig`, `src/python/runtime.zig`, and `src/app/console.zig`. Review fixes added `zero_indexed`-aware `plotSelection` dedup, `ValueError` for syntax errors, non-blocking GIL deferral during active scripts, `defer` cleanup on callable arg errors, and `Insert selection` spacing/refocus.

TDD tests seen failing before passing: `Pyramid.updateAt`, `commands.zig` formatting for computed commands, `App.deinitState` teardown order, `TestApp` end-to-end Ticket 03 + review regression tests, and headless Vulkan validation screenshot (`renders/d37/d37-overview.png`, 0 validation errors).
