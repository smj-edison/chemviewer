# Computed Variables and Find Frames (D37)

Status: ready-for-agent (approved by user 2026-12-02)

## Problem Statement

Computational chemists inspecting long trajectories (often hundreds of thousands of frames) frequently want to track geometric quantities (distances, angles, dihedrals, or derived combinations like asymmetric stretches and coordination numbers) over time without externally running a separate analysis script, and want to locate frames that satisfy structural or energetic criteria (for example, when a bond is short and a dihedral is near a specific value, or when a PLUMED collective variable crosses a threshold) and export just those frames.

## Solution

Extend chemviewer's embedded Python runtime (D36) with an **embedded Python DSL** for per-frame **computed variables** and **Find frames** filtering, backed by fast worker-side scanning directly against the frame source and edit session (zero per-frame UI round-trips):

- **Unambiguous document-relative paths**: Across all data-source commands and the embedded DSL, relative paths resolve strictly against the directory of the opened trajectory file, while absolute paths resolve directly — keeping filesystem semantics unambiguous with zero fuzzy basename matching.
- **Embedded Python DSL**: Both string expressions (`d(1, 10) < 2.5 and abs(t(1, 2, 3, 4)) > 150`) and Python callables (`lambda f: ...`) evaluate against a lightweight per-frame `Frame` object exposing `d(i, j)` (Å), `a(i, j, k)` (degrees), `t(i, j, k, l)` (degrees), `energy`, `frame` (1-based; 0-based via `cv.zero_indexed()`), `positions`, `numbers`, `cell`, `pbc`, and `data(source, variable)`, plus the Console namespace.
- **Computed variables**: Live in a **Computed** section of the Data panel (plus a one-click **Plot** button in the measurement bar for 2–4 selected atoms), stream progressively in the background into timeline lanes sharing the same collapsible/resizable/fittable lane stack and monotonic X-axis menu as attached sources, re-evaluate instantly on edited frames with automatic dynamic staleness (D32), and persist string expressions per trajectory in `remembered` (D33).
- **Find frames**: Lives in a compact floating **Find** panel (`Ctrl+F`, `View > Find`, timeline `Find` button) with Whole vs Marked range scope, expression history, coalesced match tick marks on the timeline axis, wrapping `]` / `[` and `F3` / `Shift+F3` stepping, per-lane `min`/`max` statistics over matches, and **Save matches...** exporting matching frames as XYZ or ASE `.traj`.

## User Stories

1. As a user, I want to reference an attached data file beside my open trajectory by its relative path (e.g. `"COLVAR"` or `"sub/COLVAR"`) in `cv.attach_data`, `cv.add_lane`, `cv.set_axis`, and `data("COLVAR", "cv1")`, resolved strictly against the opened file's directory, while absolute paths (`"/..."`) resolve directly.
2. As a user, I want `cv.sources()` to return the canonical paths of currently attached data sources so my scripts never have to hardcode paths.
3. As a user, I want to select 2, 3, or 4 atoms in the 3D viewport and click a one-click **Plot** button in the measurement bar to immediately plot that distance, angle, or dihedral across the whole trajectory as a timeline lane.
4. As a user, I want clicking **Plot** on a measurement whose computed variable already exists to show its lane rather than creating a duplicate or raising an error.
5. As a user, I want a **Computed** section in the Data panel where I can enter a Python expression (like `d(1, 10) - d(1, 11)` or `abs(t(1, 2, 3, 4))`), give it an optional name (defaulting to the expression), see scan progress with a Stop button, toggle its lane and dots rendering, and remove it.
6. As a user, I want **Insert selection** helpers in the Computed and Find inputs (inserting `d(i, j)` / `a(i, j, k)` / `t(i, j, k, l)` for 2–4 selected atoms) and a **Copy expr** helper on attached columns in the Data panel (copying `data("COLVAR", "cv1")`) so strict syntax is effortless to type.
7. As a user, I want computed variable lanes to sit alongside attached data lanes in the timeline with the same resizing, collapsing, dot mode, `Fit scales` / `Reset scales`, value box at the playhead, and `min`/`max` readouts.
8. As a user, I want simple `d(...)` computed variables to automatically show `Å` and `a(...)` / `t(...)` to automatically show `°` (with an optional `unit=` override in `cv.add_variable`).
9. As a user, I want any monotonic computed variable to appear in the timeline's X-axis selector alongside attached variables and built-in `frame` / `path`.
10. As a user, I want geometry terms (`d`, `a`, `t`, `positions`, `numbers`, `cell`) in computed variables and Find filters to read **edited frames** live and remain current (not stale), while accessing `energy` or `data(source, variable)` on an edited frame automatically marks that frame's sample **stale** (D32).
11. As a user, I want editing, undoing, redoing, or reverting the current frame to re-evaluate active computed variables and Find match status for that frame immediately.
12. As a user, I want per-frame `None`, `NaN`, or `Inf` values to appear as missing data (gaps in plots; `False` in Find), while syntax errors fail before scanning and runtime exceptions abort the scan immediately with the exact 1-based frame number and Python error message.
13. As a user, I want to open a compact floating **Find** panel via `Ctrl+F`, `View > Find`, or a `Find` button on the timeline beside `+ Data`.
14. As a user, I want to type a Python filter expression (such as `2.0 <= d(1, 10) <= 2.5 and energy < -100`), press Enter (or click Find), and browse previous filter expressions with Up/Down history.
15. As a user, I want to scope a Find search to either the **Whole trajectory** or the current Shift+drag **Marked range**.
16. As a user, I want matching frames to appear as distinct, zoomed-out-coalesced tick marks on the timeline axis without moving my playhead until I step.
17. As a user, I want to step through matches with `]` / `[` or `F3` / `Shift+F3` (or Prev/Next buttons in Find), wrapping around at the ends with a brief status note, while `N` stays bound to `View > Atom numbers`.
18. As a user, I want every visible timeline lane (energy, attached variables, and computed variables) to display `min` and `max` over the matching frames when a Find search is active (combining with the marked range when both are active).
19. As a user, I want to save only the matching frames as XYZ or ASE `.traj` via **Save matches...** in the Find panel, `File > Save matching frames...`, or `cv.save(path, what="matches")`.
20. As a user, I want to run arbitrary Python functions in scripts or the Console (`cv.add_variable(lambda f: ..., name="cn")` and `cv.find(lambda f: ...)`) using the same fast worker-side scanner, with scripts waiting synchronously for completion and `cv.find(...)` returning the list of matching frame numbers (respecting `cv.zero_indexed()`).
21. As a user, I want every UI action (adding/removing computed variables, toggling lanes/dots, running/clearing Find, stepping matches, saving matches) to go through the shared `Command` schema and echo runnable `cv.*` Python into the Console.
22. As a user, I want string-expression computed variables (and their lane visibility, dots, height, collapsed state, fitted scale, and X-axis selection) to be remembered per trajectory in `remembered` so reopening restores and re-evaluates them automatically, while Python callables remain session-only.
23. As a user without Python 3.9+ configured, I want the Computed section and Find panel to display a clear inline notice with an **Open Console...** button rather than crashing or silently doing nothing.

## Implementation Decisions

### Strict Document-Relative Path Semantics
- Centralize data-source path resolution on one helper taking the open document's path (if on disk) and a user/script path string: absolute paths canonicalize directly; relative paths join onto the opened document's directory and canonicalize. Pasted/unsaved documents have no directory, so relative paths strictly fail with `SourceNotFound`.
- Apply this resolution uniformly across all data-source commands (`attach_data`, `detach_data`, `add_lane`, `remove_lane`, `lane_dots`, `set_axis`, `set_time_unit`, `confirm_alignment`, `reset_alignment`, `set_alignment_rule`, `set_alignment`) and `f.data(source, variable)`.
- When echoing UI data commands or copying a `data(...)` reference, format the path relative to the opened document's directory when it lies inside that directory, else use its canonical path.
- Add read-only `cv.sources()` returning the list of canonical paths of currently attached sources.

### Worker-Side `Frame` Object & Embedded Python DSL Scanner
- Add a lightweight CPython Stable ABI heap type (or bound helper object) representing one frame on the Python worker thread without allocating full coordinate lists unless `positions`/`numbers`/`cell` are accessed.
- Exposed attributes and methods on `f` (and bound directly into expression globals for string expressions):
  - `d(i, j)` -> Euclidean distance in Å (raw Cartesian, matching the measurement bar and `cv.distance`).
  - `a(i, j, k)` -> angle in degrees `[0, 180]`.
  - `t(i, j, k, l)` -> IUPAC dihedral in degrees `(-180, 180]`.
  - `energy` -> `float` or `None` (on an edited frame, returns the file's energy and sets the frame's dynamic `touched_stale` flag).
  - `frame` -> 1-based frame index (`0`-based when invoked through `cv.zero_indexed()`).
  - `positions`, `numbers`, `cell`, `pbc` -> lazily constructed Python objects from the current frame (edited atoms when edited).
  - `data(source, variable)` -> aligned value from the attached source snapshot at that frame (`None` if outside the source's aligned rows; `ValueError` if `source` or `variable` does not exist; sets `touched_stale` when the frame is edited).
- Indexing follows D36: 1-based by default, 0-based when created via `cv.zero_indexed()`; out-of-range atom indices raise `IndexError`.
- String expressions compile once via `Py_CompileString(..., Py_eval_input)` before scanning so syntax errors fail immediately; evaluation merges the user's Console globals with the per-frame helper bindings (per-frame helpers take precedence). Callables receive `f` directly.
- Scanning runs directly on the Python worker thread against a read-only snapshot of the trajectory `Source` (thread-safe positional reads), cloned edited-frame overrides, and an attached-data snapshot (immutable alignments + column slices locked briefly at scan start / refresh), with zero per-frame UI thread round-trips.
- Results stream in chunks (~256–512 frames per batch) into shared mutex-protected buffers (computed-variable values + stale bitset + min/max pyramid; Find match bitset/sorted list) with atomic cancellation and progress counters. From Python scripts, the worker executes synchronously and returns results directly; from the UI, the worker runs asynchronously while the UI renders progress and streams partial curves/ticks.

### Computed Variables & Timeline Integration
- Represent each computed variable with its unique name, origin (persisted expression string vs session-only callable), inferred or explicit unit, per-frame values (`NaN` for missing/uncomputed), per-frame stale bitset, `Pyramid` for O(log N) min/max queries, scan state (`scanning` with progress, `done`, `failed` with frame number + message, `cancelled`), and lane presentation state (`Layout.Slot`, `points`, `fitted` scale).
- Integrate computed variable lanes into the existing timeline lane stack so resizing, collapsing, scrolling, `Fit scales` / `Reset scales`, value boxes, and stale dashed rendering work identically to attached data lanes.
- Expose monotonic computed variables in the timeline X-axis dropdown using the same monotonic coordinate machinery as attached variables.
- On geometry edits, undo, redo, or revert of frame `i`, trigger a fast single-frame re-evaluation of active computed variables and the active Find filter for frame `i` (updating the pyramid and match set in place).

### Find Frames, Match Ticks, Stats, & Saving Matches
- Maintain an active Find state holding the filter expression (or callable label), scope (`whole` or `range`), sorted matching frame indices (plus fast O(1) membership / binary search for next/prev and pixel-column coalescing), scan progress/error state, and expression history.
- Draw match ticks on the timeline axis coalesced by pixel column so large match counts stay crisp and O(width) to draw.
- Keyboard shortcuts: `Ctrl+F` opens/focuses Find; `]` and `F3` jump to next match (wrapping around with a status message); `[` and `Shift+F3` jump to previous match; `N` remains `View > Atom numbers`.
- Extend lane range readouts to compute and display `min` / `max` over matching frames (intersecting with the Shift+drag marked range when both are active).
- Extend the streaming writer (`saving`) with a `.matches` target (copied list of matching frame indices) so `File > Save matching frames...`, **Save matches...** in the Find panel, and `cv.save(path, what="matches")` share one atomic streaming save path for both XYZ and ASE `.traj`.

### Command Schema & `remembered` v2
- Extend the shared comptime `Command` union with:
  - `add_variable(expr, name=None, unit=None, plot=True)` (string expression; Python callable overload handled directly by the Python module wrapper)
  - `remove_variable(name)`
  - `variable_lane(name, on)`
  - `variable_dots(name, on)`
  - `find(expr, start=None, end=None)` (string expression; Python callable overload handled directly by the Python module wrapper)
  - `clear_find()`
  - `next_match()` / `prev_match()`
  - `SaveWhat.matches` on existing `save(...)`
  - Read-only queries: `sources()`, `variables()`, `variable_values(name)`, `matches()`.
- Bump `remembered` format to `chemviewer remembers 2` (clean strict versioning per D33) to persist string-expression computed variables, their lane state (order, visibility, dots, height, collapsed, fitted scale), and computed-variable X-axis choice per trajectory.

## Testing Decisions

Three high-leverage external-behavior seams (testing outcomes, never internal details):

1. **Pure-Zig Path, Recall, & Data-Model Seam**:
   - Document-relative vs absolute path resolution (inside dir, sibling dir, absolute, unsaved pasted doc rejection).
   - Computed variable value/staleness/pyramid queries, match-set binary search & wrap-around stepping, range+match min/max intersection, and `remembered` v2 serialization/deserialization round-trips.
2. **Headless `TestApp` + Real CPython Seam**:
   - Exhaustive `Command` CPython round-trip test automatically verifying all new D37 commands format and parse back identically.
   - End-to-end worker-side scans via `TestApp` + real CPython: string expressions (`d`, `a`, `t`, `energy`, `data("COLVAR", "cv1")`, Console globals), Python callables (`lambda f: ...`), `cv.zero_indexed()`, edited frames (live geometry vs dynamic `stale` on `energy`/`data`), single-frame re-evaluation on edit/undo/revert, `None`/`NaN` missing handling, strict syntax/runtime errors with exact frame number, duplicate-name `ValueError`, Stop cancellation, wrapping `next_match`/`prev_match`, and `cv.save(..., what="matches")` verified against written XYZ and `.traj` files.
3. **Headless GUI & Vulkan Seam**:
   - Offscreen `--replay` + `--screenshot` with `VK_LAYER_KHRONOS_validation` visually inspecting Computed lanes, dynamic stale dashing, `matches: min … max …` readouts, Find panel, coalesced match tick marks, and the measurement-bar `Plot` button with zero Vulkan validation errors.

Prior art: `src/data/recall.zig` (round-trip persistence tests), `src/data/stale.zig` (staleness unit tests), `src/commands.zig` (exhaustive CPython round-trip test), and `TestApp` + `runPython` at the end of `src/app/App.zig`.

## Out of Scope

- General expression-to-PLUMED translation (covered by D38's dedicated live PLUMED panel).
- Minimum-image convention / periodic wrapping in `d`/`a`/`t` (deferred until periodic-cell measurement support lands uniformly across the viewer).
- Persisting arbitrary Python callables (`lambda f: ...`) across restarts (session-only; string expressions persist in `remembered`).
