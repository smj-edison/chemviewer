# 06: Remember computed variables per trajectory (D33 / recall v2)

**What to build:** Persist string-expression computed variables (name, expression, unit, lane visibility, dots, height, collapsed state, fitted scale, and computed-variable X-axis choice) per trajectory in `remembered` (`chemviewer remembers 2`) so reopening a trajectory brings back its computed variables and automatically starts re-evaluating them, while session-only Python callables are not written.

**Blocked by:** 03 (Computed variables as timeline lanes, Data panel UI, & one-click Plot)

**Status:** resolved

- [x] `remembered` format bumps cleanly to `chemviewer remembers 2` and round-trips string-expression computed variables (including escaped expressions, optional unit, lane visibility, dots, height, collapsed state, fitted scale, and computed-variable axis selection) alongside existing sources, alignments, lanes, and view window.
- [x] Session-only computed variables created from Python callables (`lambda f: ...`) are cleanly omitted when writing `remembered`.
- [x] Reopening a remembered trajectory restores its string-expression computed variables, lane layout, and X-axis selection, and schedules background evaluation automatically once Python is available.
- [x] `F5` reload preserves active computed variables and re-evaluates them against the reloaded trajectory.
- [x] Pure-Zig `recall` round-trip unit tests and `TestApp` reopen/reload tests verify full persistence and clean handling of malformed lines and older header versions.

## Answer

Implemented in `1abe002` (merged in `57d9058`, quit-teardown fix in `f69a573`): bumped `src/data/recall.zig` strictly to `"chemviewer remembers 2"` with quoted string escaping for `computed` and `axis computed` lines, added `ScanState.pending` + `restoreExpr`/`startPending` in `src/app/computed.zig`, wired capture/restore/reload in `src/app/recall.zig` (preserving both `.expr` and `.callable` across `F5` reload while omitting session-only callables from disk), and fixed `App.deinitState` to call `closeDocument()` before `console.deinit` so quitting directly persists computed variables.

TDD tests seen failing before passing: `recall.zig` `ComputedVariable` v2 unit tests, close/reopen restoration `TestApp` test, Python-unavailable deferred restore test, `F5` reload preservation test, and the direct-quit `deinit()` recall regression test.
