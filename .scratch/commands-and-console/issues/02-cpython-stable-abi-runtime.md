# 02: CPython Stable ABI runtime and worker thread

**What to build:** Runtime dynamic loader (`std.DynLib` / `dlopen` / `LoadLibrary`) for CPython 3.9+ Stable ABI with zero build-time `libpython` linking, interpreter discovery (`--python`, settings, `VIRTUAL_ENV`/`CONDA_PREFIX`/`PIXI_ENVIRONMENT_PREFIX`, `python3` on `PATH`), dedicated `std.Io` script worker thread + request/reply channel, `stdout`/`stderr` capture and terminal mirroring, `Stop` interruption, comptime-generated `cv.*` Python wrappers + `cv.zero_indexed()` view, and an exhaustive CPython round-trip test over every `Command` variant.

**Blocked by:** 01: Command schema and console log

**Status:** resolved

- [x] Runtime Stable ABI loader opens `libpython` from a discovered `python` executable (probing shared library path and `sys.path`/`prefix` once) without compile-time Python link dependencies
- [x] Dedicated `std.Io` worker thread runs Python code off the UI thread and sends `cv.*` command/query requests through a thread-safe request/reply channel with wake callback
- [x] `cv` module command wrappers are generated from the `Command` schema; `cv.zero_indexed()` returns an isolated 0-based view object without mutating global state
- [x] Exhaustive CPython round-trip test formats every `Command` variant with `formatPython`, executes it in real CPython against a recording bridge, and asserts the decoded `Command` equals the original
- [x] Python `sys.stdout` / `sys.stderr` capture routes into the Console callback and mirrors safely to process `stdout`/`stderr`; `Stop` interrupts a running Python loop with `KeyboardInterrupt`
- [x] Missing/invalid Python path fails gracefully without crashing or leaking memory (tested on failure paths)

## Answer

Implemented the runtime-loaded CPython 3.9+ Stable ABI loader and interpreter discovery (`src/python/abi.zig`) and the dedicated `std.Io` script worker thread, request/reply bridge, `stdout`/`stderr` capture + terminal mirroring, `Stop` interruption, `cv.zero_indexed()` view, and comptime-generated `cv.*` wrappers (`src/python/runtime.zig`). All 156 unit tests pass, including the exhaustive CPython round-trip test over all 47 `Command` variants (which caught and fixed a dangling slice in `sampleForTag`), `zero_indexed()` index translation and bounds checks, `Stop` interruption of an infinite loop, and missing-interpreter failure paths. Ticket `03` wires the Console panel and core commands into `App`.
