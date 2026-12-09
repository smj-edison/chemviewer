# 01: Document-relative data source path resolution & cv.sources()

**What to build:** Make all data-source path references use strict, unambiguous filesystem semantics — relative paths resolve against the directory of the opened trajectory file, while absolute paths resolve directly — across every data command (`attach_data`, `detach_data`, `add_lane`, `remove_lane`, `lane_dots`, `set_axis`, `set_time_unit`, `confirm_alignment`, `reset_alignment`, `set_alignment_rule`, `set_alignment`). Echo relative paths in the Console when an attached source sits inside the opened file's directory, and add a read-only `cv.sources()` query returning the canonical paths of all attached sources.

**Blocked by:** None (can start immediately)

**Status:** resolved

- [x] A relative path like `"COLVAR"` or `"sub/COLVAR"` passed to `cv.attach_data`, `cv.add_lane`, `cv.remove_lane`, `cv.lane_dots`, `cv.set_axis`, `cv.set_time_unit`, alignment commands, or `cv.detach_data` resolves strictly relative to the opened document's directory and matches only the canonical file at that path (never fuzzy basename matching in another directory).
- [x] An absolute path (e.g. starting with `/` on POSIX) resolves directly regardless of the opened document's directory.
- [x] When the open document has no file on disk (e.g. a pasted structure), relative data-source paths strictly fail rather than falling back to the process working directory.
- [x] UI actions on attached sources inside the opened document's directory echo clean relative paths (e.g. `cv.add_lane("COLVAR", "d1")`), while sources outside that directory echo their canonical path.
- [x] Read-only `cv.sources()` returns a Python `list[str]` of canonical paths for all currently attached sources without echoing to the Console.
- [x] Unit and `TestApp` + CPython tests cover relative, nested-relative, outside-directory absolute, wrong-directory rejection, unsaved-document rejection, and `cv.sources()`.

## Answer

Implemented in `26448f3` (merged in `34165ef`): added `src/data/source_path.zig` (`resolve`, `resolveForLookup`, `formatForDoc`) with strict document-relative vs absolute filesystem resolution, wired it uniformly across all 11 data commands and 12 UI echo sites (`src/app/data.zig`, `src/app/console.zig`, `src/app/plot.zig`), and added read-only `cv.sources()` (`src/python/runtime.zig`, `src/app/console.zig`).

TDD tests seen failing before passing: `source_path.zig` unit tests (`EmptyPath`/path mismatch), `cv.sources()` `TestApp` test (`AttributeError`), and document-relative `TestApp` test (`Could not attach sub/COLVAR: FileNotFound`).
