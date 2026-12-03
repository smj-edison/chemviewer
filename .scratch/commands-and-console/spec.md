# Commands, Console, and Embedded Python (D36)

Status: ready-for-agent (approved by user 2026-12-02)

## Problem Statement

Today, every user action in chemviewer (selecting atoms, editing internal coordinates, cutting bonds, marking ranges, attaching data, switching styles, saving files) can only be performed by clicking through the GUI or passing a small fixed set of startup CLI flags. Computational chemists cannot see the scripted equivalent of what they just did, cannot copy a sequence of interactive actions to replay on another trajectory, cannot run custom Python analysis or batch edits inside the viewer, and cannot drive a live viewer session over `stdin`/`stdout` from external workflows or coding agents.

## Solution

Introduce a FreeCAD-style **command** layer, a floating **console** panel, and an embedded CPython 3.9+ Stable ABI runtime running on a dedicated script thread:

- Every user action builds a typed **command** and runs through one dispatcher, echoing the exact Python call (`cv.select([12, 15])`) and its result or error into the **console**.
- The **console** lets the user inspect echoed commands, copy them as a script, toggle `Verbose` (for camera moves and intermediate gesture steps), and execute arbitrary Python live against the viewer.
- The embedded CPython interpreter runs on its own worker thread (so long scripts never freeze the 3D viewport), exposes the `cv` module generated from the exact same command schema as the UI, mirrors output to `stdout`/`stderr`, and can be driven from `--script FILE` or interactively/over pipes with `--repl`.

## User Stories

1. As a user, I want to open and close a floating Console panel from `View > Console` (and a keyboard shortcut), with its open state, position, size, and `Verbose` toggle remembered across runs.
2. As a user, I want every mutating UI action (selecting atoms, cutting bonds, editing distances/angles/dihedrals, Alt-dragging fragments, deleting, pasting, reverting, undoing/redoing, navigating frames, playing/pausing, marking ranges, diffing, changing styles/themes, attaching data, adding lanes, saving) to echo as a clean, runnable Python call (`cv.<name>(...)`) in the Console.
3. As a user, I want each echoed command to show its result (if meaningful) or error/refusal inline, so I can see why an action failed or what it produced.
4. As a user, I want interactive gestures (Alt-dragging atoms, scrubbing, orbiting) to run at full frame rate without stuttering, echoing only the final committed command when the gesture ends unless `Verbose` is enabled.
5. As a user, I want hover never to be echoed even when `Verbose` is enabled.
6. As a user, I want a `Copy` button and a `Clear` button in the Console so I can copy a reproducible script of my session into a `.py` file.
7. As a user, I want to type single-line or multi-line Python expressions and statements directly into the Console input box (with Up/Down command history) and see `print()` output, return values, and Python tracebacks appear in the Console.
8. As a user, I want the 3D viewport, camera, and Console scrolling to remain completely responsive while a long Python script is running, with a `Stop` button to interrupt a runaway script.
9. As a user, I want Python scripts calling `cv.goto(50)` on a streamed trajectory to wait transparently until frame 50 is loaded so subsequent lines immediately read or edit frame 50's atoms.
10. As a user, I want Python scripts calling `cv.save(...)` to show progress in the status bar and wait until the atomic save finishes (or raise an error if cancelled with Esc or if saving fails).
11. As a user, I want Python scripts calling `cv.open(...)`, `cv.reload()`, `cv.close()`, or `cv.paste(..., as_new=True)` when there are unsaved edits to prompt the same "Not saved yet" modal as the UI (raising a cancellation error if cancelled), while also accepting `discard=True` for unattended scripts.
12. As a user, I want every mutating command run from Python to record one undo step in the same edit session as UI actions, so `Ctrl+Z` undoes scripted edits cleanly.
13. As a user, I want read-only inspection helpers (`cv.frame()`, `cv.frame_count()`, `cv.selected()`, `cv.positions()`, `cv.numbers()`, `cv.elements()`, `cv.energy()`, `cv.cell()`, `cv.pbc()`, `cv.distance(i, j)`, `cv.angle(i, j, k)`, `cv.dihedral(i, j, k, l)`) so I can inspect and filter trajectories in Python.
14. As a user, I want read-only inspection helpers to accept an optional `frame=` argument that reads directly from the frame source and edit session without moving the playhead or rebuilding the 3D scene, so scanning tens of thousands of frames in Python is fast.
15. As a user, I want all atom and frame indices in `cv` to be 1-based (matching the UI and atom labels), and `cv0 = cv.zero_indexed()` to return a 0-based view object for natural use with ASE and NumPy without mutating global state.
16. As a user, I want to point chemviewer at my existing `venv`, `pixi`, `conda`, or system Python 3.9+ interpreter (via `--python PATH`, settings, or active environment variables) so my installed packages (`numpy`, `ase`, etc.) are importable directly inside chemviewer.
17. As a user running chemviewer on a machine without Python 3.9+ configured, I want the viewer to start cleanly and show a clear message and interpreter picker in the Console rather than crashing.
18. As a user or workflow script, I want `chemviewer FILE --script run.py` to execute a Python script once the file opens, mirror `stdout`/`stderr` to the terminal, and exit non-zero on uncaught exceptions.
19. As a user or coding agent, I want `chemviewer FILE --repl` to read Python statements from `stdin` (including multi-line blocks) on the same script thread and namespace as the in-app Console, mirroring output and echoed commands to `stdout`/`stderr` and flushing after each statement.
20. As a user launching chemviewer from a desktop menu (with no attached terminal), I want output mirroring to ignore closed or broken pipes silently and never hang or panic.

## Implementation Decisions

### Single Command Schema (Zero Behavioral Drift)

- Define a headless **Command** module holding a typed tagged union of all user/script actions, their parameter structs, and one canonical `formatPython` serializer derived via comptime reflection over the union and struct field metadata.
- Every command executes through one shared dispatcher on the UI thread that mutates application state (`App`, `EditSession`, `Picks`, `Document`, `Renderer` style, `Timeline`, `Data`, `Saving`).
- UI actions build a `Command` directly, call the dispatcher on the UI thread without ever acquiring the Python GIL (guaranteeing zero UI stalls even if Python is blocked in a C extension), and append the formatted Python call plus outcome to the **Console** log.
- The Python `cv` module's command callables are generated from the exact same comptime `Command` metadata: each wrapper parses Python arguments into the corresponding `Command` variant, sends it over the script-to-UI channel, and awaits the UI thread's reply from the exact same dispatcher.

### Command & Query Surface (v1)

- **File**: `open(path, discard=False)`, `save(path, what="frame", frame=None, range=None)`, `reload(discard=False)`, `close(discard=False)`.
- **Navigation & playback**: `goto(frame)`, `play()`, `pause()`, `fps(rate)`, `loop(on=True)`, `interpolate(on=True)`, `lock_rotation(on=True)`, `mark_range(start, end)`, `clear_range()`.
- **Selection & cuts**: `select(atoms)`, `deselect(atoms)`, `clear_selection()`, `select_molecule()`, `select_all()`, `cut_bond(i, j)`, `restore_cuts()`.
- **Editing**: `set_distance(i, j, value)`, `set_angle(i, j, k, value)`, `set_dihedral(i, j, k, l, value)`, `move(delta, atoms=None, base=None)`, `twist(degrees, atoms=None, base=None, grabbed=None)`, `rotate(axis, degrees, atoms=None, pivot=None)`, `delete()`, `paste(text, as_new=False, discard=False)`, `revert_frame()`, `undo()`, `redo()`.
- **Diff**: `diff_ref(frame=None)`, `clear_diff()`, `ref_bonds(on=True)`, `overlay(on=True)`.
- **Display & camera**: `style(name)`, `theme(name)`, `backdrop(name)`, `atom_numbers(on=True)`, `fit()`, and verbose-only camera commands `orbit(dx, dy)`, `pan(dx, dy)`, `zoom(steps)`.
- **Data & timeline**: `attach_data(path)`, `add_lane(source, variable)`, `set_axis(name, source=None)` (`source` required for data variables; omitted only for built-in `"frame"` / `"path"`), `view_window(start, end)`.
- **Read-only queries** (return plain Python lists/tuples/ints/floats/strings/None; accept optional `frame=` where frame-dependent): `frame()`, `frame_count()`, `selected()`, `positions(frame=None)`, `numbers(frame=None)`, `elements(frame=None)`, `energy(frame=None)`, `cell(frame=None)`, `pbc(frame=None)`, `distance(i, j, frame=None)`, `angle(i, j, k, frame=None)`, `dihedral(i, j, k, l, frame=None)`, `zero_indexed()`.
- **Indexing**: 1-based by default for atoms and frames; out-of-range indices raise `IndexError`. `cv.zero_indexed()` returns a view object that offsets incoming/outgoing atom and frame indices by 1 without changing global state.

### CPython Stable ABI Runtime Loader & Worker Thread

- Load CPython dynamically at runtime (`std.DynLib` / `dlopen` / `LoadLibrary`) using only CPython 3.9+ Stable ABI entry points (~35–45 symbols). No compile-time linking against `libpython`, keeping cross-compilation and `zig build` dependency-free.
- Interpreter discovery order: (1) `--python PATH` CLI flag; (2) remembered `python_path` setting; (3) active environment (`VIRTUAL_ENV`, `CONDA_PREFIX`, `PIXI_ENVIRONMENT_PREFIX`); (4) `python3` / `python` on `PATH`. Given an executable path, probe it once for its shared library path, `sys.prefix`, and `sys.path` entries so environment packages (`numpy`, `ase`, etc.) resolve automatically.
- Run CPython on one dedicated `std.Io` worker thread (portable across Linux, macOS, Windows per D5).
- Script-to-UI requests travel through a bounded `std.Io` request/reply channel; posting a request pushes a custom SDL user event so the main loop wakes immediately instead of waiting on a frame timer. The UI thread drains pending requests for a small per-frame time budget (~4 ms) so rapid bursts process quickly without starving rendering.
- Asynchronous operations requested by Python (`goto` on an uncached streamed frame, `save` stepping frame-by-frame, `open`/`close`/`reload`/`paste(as_new=True)` waiting on the "Not saved yet" modal) remain parked on the UI thread as a pending reply while the UI renders normally, completing the reply once settled, finished, or cancelled.
- Fast `frame=` queries read directly via `Source.loadFrame` / `Source.loadEnergy` (thread-safe) merged with an `EditSession` lookup without changing the timeline position or rebuilding the scene.
- `Stop` in the Console sets a cancellation flag (immediately failing any parked UI wait with `KeyboardInterrupt`) and injects `KeyboardInterrupt` into the Python worker thread via `PyThreadState_SetAsyncExc`.

### Console Panel & Terminal `--repl` / `--script`

- **Console log**: headless ring/list buffer of typed entries (`command`, `input`, `output`, `error`) shared by the UI panel and terminal mirroring. Supports copying all echoed commands as a clean Python script.
- **Console UI**: floating ImGui window (`View > Console`, shortcut `` ` ``), remembered open/closed and `Verbose` flag in `settings.json`, auto-scrolling log, input box with `Enter` to run, `Shift+Enter` for newline, `Up`/`Down` input history, `Copy`, `Clear`, `Stop` (while running), and interpreter status/picker when Python is unavailable.
- **Output mirroring & CLI**: redirect Python `sys.stdout` and `sys.stderr` into the Console log and mirror to process `stdout`/`stderr` (ignoring write/broken-pipe errors). `--script FILE` runs `FILE` once startup finishes and exits non-zero on error. `--repl` spawns a `stdin` reader feeding the same worker thread via Python's `codeop` / `InteractiveConsole` compiler, echoing results/commands and flushing after each statement so piped agents or terminal users get clean synchronous responses.

## Testing Decisions

Four focused, high-leverage seams (no brittle internal-state tests):

1. **Command Schema & Formatting seam (pure Zig, headless)**: unit-test formatting of every `Command` variant (escaping, optional args, 1-based indices, floats), plus **exhaustive CPython round-trip test** iterating over every `Command` variant (`formatPython(cmd)` → execute in real CPython against a recording mock/dispatcher → assert decoded `Command` equals original `cmd`), guaranteeing zero drift between UI echoing and Python execution.
2. **Dispatcher + `TestApp` seam (headless, no window)**: test UI-triggered actions and `Command` execution through `TestApp`, verifying identical state, undo/redo history, error/refusal handling, `Verbose` filtering, and failure-path preservation.
3. **Python Worker Thread & Channel seam (real CPython via Stable ABI, headless)**: test end-to-end execution of Python snippets through the worker thread and UI-inbox pump — covering `cv.*` mutations, `cv.zero_indexed()` view, `frame=` queries on multi-frame trajectories, streamed `goto` settling, `save` completion, `Not saved yet` cancel/discard semantics, `stdout`/`stderr` capture, and interrupting an infinite loop via `Stop`.
4. **CLI `--script` & `--repl` seam (offscreen binary smoke test)**: run `SDL_VIDEO_DRIVER=offscreen zig-out/bin/chemviewer` with `--script` and piped `--repl` commands, verifying stdout/stderr output, exit codes on errors, and saved output files.

Prior art: `src/saving.zig` (headless state machine + failure-path tests), `src/settings.zig` (comptime field reflection + round-trip tests), and `TestApp` at the end of `src/app/App.zig`.

## Out of Scope

- Bundling a relocatable standalone Python distribution inside Linux/Windows/macOS release installers and `pip` package management UI (follow-up packaging effort plugging into the same Stable ABI loader).
- Grouped undo context manager (`with cv.undo_group():`) and NumPy zero-copy buffer protocol views (plain Python lists/tuples keep 3.9+ Stable ABI simple; can be added later).
- Computed timeline lanes (`d(i-j)`, `Find frames` — D37) and embedded PLUMED panel (D38); both will plug into this command layer next.
- Replacing `--record` / `--replay` performance recordings.

## Further Notes

- Every new feature added after D36 (starting with D37 and D38) adds its actions as `Command` variants so console echoing and Python scriptability come for free.
- Keep `src/root.zig` pure Zig with zero C or dynamic-library dependencies: the `Command` schema and `Console` log live in pure headless Zig, while the `dlopen` CPython bridge lives beside the executable modules.
