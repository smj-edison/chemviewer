# 04: Find frames, timeline match ticks, stepping, & filtered lane stats

**What to build:** Deliver end-to-end **Find frames** filtering: a compact floating Find panel (`Ctrl+F`, `View > Find`, timeline `Find` button) with Enter-to-run, expression history, Whole vs Marked range scope, `Insert selection`, progress/Stop, coalesced match tick marks on the timeline axis, wrapping `]` / `[` and `F3` / `Shift+F3` navigation, per-lane `min`/`max` statistics over matching frames, live single-frame re-evaluation on edits, and the `cv.find` / `clear_find` / `next_match` / `prev_match` / `matches` commands and queries.

**Blocked by:** 02 (Worker-side Frame object & embedded Python DSL scanner)

**Status:** ready-for-agent

- [ ] Compact floating **Find** panel opens via `Ctrl+F`, `View > Find`, or a `Find` button beside `+ Data` on the timeline, with expression input (runs on Enter or clicking Find, Up/Down history), `Insert selection` helper, Whole trajectory vs Marked range scope toggle, live match count, Prev/Next/Clear buttons, progress `%` + `Stop`, inline error display, and a clear inline notice + **Open Console...** button if Python is unavailable.
- [ ] Matching frames are drawn as distinct tick marks along the timeline axis, coalesced per pixel column when zoomed out so dense matches on large trajectories stay fast and legible; running Find does not move the playhead automatically.
- [ ] `]` / `[` and `F3` / `Shift+F3` step to the next/previous matching frame, wrapping around at the ends with a brief inline status note; `N` stays bound to `View > Atom numbers` (and Help table documents the Find shortcuts).
- [ ] Every visible timeline lane (energy, attached variables, and computed variables if present) shows `min` / `max` over matching frames under its label when Find is active (intersecting with the marked range when both are active).
- [ ] Editing, undoing, redoing, or reverting a frame re-evaluates the active Find filter on that frame immediately so its match tick and count stay accurate.
- [ ] Shared `Command` + `cv.*` API implemented and echoed from UI: `cv.find(expr, start=None, end=None)` (string or callable; returns `list[int]` of matching frame numbers respecting `cv.zero_indexed()`), `cv.clear_find()`, `cv.next_match()`, `cv.prev_match()`, and read-only `cv.matches()`.
- [ ] Exhaustive `Command` CPython round-trip test, `TestApp` + CPython tests, and headless screenshot verification with Vulkan validation pass cleanly.
