# 06: Read-only queries and fast frame reads

**What to build:** Read-only `cv` inspection helpers (`frame()`, `frame_count()`, `selected()`, `positions(frame=None)`, `numbers(frame=None)`, `elements(frame=None)`, `energy(frame=None)`, `cell(frame=None)`, `pbc(frame=None)`, `distance(i, j, frame=None)`, `angle(i, j, k, frame=None)`, `dihedral(i, j, k, l, frame=None)`), respecting `cv.zero_indexed()` and supporting fast `frame=` queries that read directly from `Source` + `EditSession` without moving the playhead or rebuilding the scene.

**Blocked by:** 03: Console panel and core commands

**Status:** resolved

- [x] All read-only query helpers return plain Python types (`int`, `float`, `str`, `list`, `None`) and never echo to the Console when called by scripts
- [x] Optional `frame=` parameter reads edited atoms from `EditSession` when present or directly from `Source` without changing `timeline position` or triggering scene rebuilds
- [x] 1-based indexing by default (raising `IndexError` on out-of-range atoms/frames) and 0-based indexing through `cv.zero_indexed()`
- [x] CPython tests verify geometry measurements, edited-frame visibility, multi-frame `frame=` scans, `zero_indexed()`, and out-of-range error handling

## Answer

Implemented all 12 read-only `cv.*` queries (`frame`, `frame_count`, `selected`, `positions`, `numbers`, `elements`, `energy`, `cell`, `pbc`, `distance`, `angle`, `dihedral`) in `src/app/console.zig` with `loadFrameForQuery` reading directly from `EditSession` / `Source` without moving the playhead or rebuilding the scene. Verified with `TestApp` + CPython tests (`zig build test`).
