# 06: Remember computed variables per trajectory (D33 / recall v2)

**What to build:** Persist string-expression computed variables (name, expression, unit, lane visibility, dots, height, collapsed state, fitted scale, and computed-variable X-axis choice) per trajectory in `remembered` (`chemviewer remembers 2`) so reopening a trajectory brings back its computed variables and automatically starts re-evaluating them, while session-only Python callables are not written.

**Blocked by:** 03 (Computed variables as timeline lanes, Data panel UI, & one-click Plot)

**Status:** ready-for-agent

- [ ] `remembered` format bumps cleanly to `chemviewer remembers 2` and round-trips string-expression computed variables (including escaped expressions, optional unit, lane visibility, dots, height, collapsed state, fitted scale, and computed-variable axis selection) alongside existing sources, alignments, lanes, and view window.
- [ ] Session-only computed variables created from Python callables (`lambda f: ...`) are cleanly omitted when writing `remembered`.
- [ ] Reopening a remembered trajectory restores its string-expression computed variables, lane layout, and X-axis selection, and schedules background evaluation automatically once Python is available.
- [ ] `F5` reload preserves active computed variables and re-evaluates them against the reloaded trajectory.
- [ ] Pure-Zig `recall` round-trip unit tests and `TestApp` reopen/reload tests verify full persistence and clean handling of malformed lines and older header versions.
