# 02: Worker-side Frame object & embedded Python DSL scanner

**What to build:** Build the core worker-side evaluation engine for D37: a lightweight CPython `Frame` object exposing `d(i, j)` (Å), `a(i, j, k)` (degrees), `t(i, j, k, l)` (degrees), `energy`, `frame`, lazy `positions`/`numbers`/`cell`/`pbc`, and `data(source, variable)` (using the document-relative path resolution from ticket 01), plus a chunked trajectory scanner that evaluates either a compiled Python expression string (with those helpers + Console globals in scope) or a Python callable `fn(f)` directly on the Python worker thread against a read-only `Source` + edit snapshot + attached-data snapshot with zero per-frame UI round-trips.

**Blocked by:** 01 (Document-relative data source path resolution & cv.sources())

**Status:** ready-for-agent

- [ ] A lightweight CPython `Frame` object provides `d(i, j)`, `a(i, j, k)`, `t(i, j, k, l)`, `energy`, `frame`, `positions`, `numbers`, `cell`, `pbc`, and `data(source, variable)` without allocating `positions` lists unless accessed.
- [ ] Both 1-based (default) and 0-based (`cv.zero_indexed()`) indexing work consistently for `d`, `a`, `t`, and `frame`; out-of-range atom indices raise `IndexError`.
- [ ] String expressions compile once before scanning (failing immediately on syntax errors) and run with per-frame helpers plus the user's Console globals in scope; Python callables receive `f` directly.
- [ ] Scanning reads edited frames' atoms live (not stale) and dynamically sets a per-frame `stale` flag whenever `energy` or `data(source, variable)` is accessed on an edited frame.
- [ ] `data(source, variable)` uses document-relative/canonical path resolution, returns `None` when a frame falls outside the source's aligned rows, and raises `ValueError` for unknown source or variable names.
- [ ] Per-frame `None`, `NaN`, or `Inf` maps cleanly to missing (`NaN` for scalar scans / `false` for boolean scans), while any Python runtime exception aborts the scan immediately with the exact 1-based frame number and error text.
- [ ] Chunked scanning supports clean atomic cancellation and single-frame re-evaluation for an edited frame, with no memory leaks under `std.testing.allocator`.
- [ ] Headless `TestApp` + real CPython tests verify geometry accuracy against `cv.distance`/`angle`/`dihedral`, Console globals, `zero_indexed()`, `data(...)`, dynamic staleness on edited frames, missing values, strict error abort with frame number, and cancellation.
