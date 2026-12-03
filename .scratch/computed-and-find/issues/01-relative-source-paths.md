# 01: Document-relative data source path resolution & cv.sources()

**What to build:** Make all data-source path references use strict, unambiguous filesystem semantics — relative paths resolve against the directory of the opened trajectory file, while absolute paths resolve directly — across every data command (`attach_data`, `detach_data`, `add_lane`, `remove_lane`, `lane_dots`, `set_axis`, `set_time_unit`, `confirm_alignment`, `reset_alignment`, `set_alignment_rule`, `set_alignment`). Echo relative paths in the Console when an attached source sits inside the opened file's directory, and add a read-only `cv.sources()` query returning the canonical paths of all attached sources.

**Blocked by:** None (can start immediately)

**Status:** ready-for-agent

- [ ] A relative path like `"COLVAR"` or `"sub/COLVAR"` passed to `cv.attach_data`, `cv.add_lane`, `cv.remove_lane`, `cv.lane_dots`, `cv.set_axis`, `cv.set_time_unit`, alignment commands, or `cv.detach_data` resolves strictly relative to the opened document's directory and matches only the canonical file at that path (never fuzzy basename matching in another directory).
- [ ] An absolute path (e.g. starting with `/` on POSIX) resolves directly regardless of the opened document's directory.
- [ ] When the open document has no file on disk (e.g. a pasted structure), relative data-source paths strictly fail rather than falling back to the process working directory.
- [ ] UI actions on attached sources inside the opened document's directory echo clean relative paths (e.g. `cv.add_lane("COLVAR", "d1")`), while sources outside that directory echo their canonical path.
- [ ] Read-only `cv.sources()` returns a Python `list[str]` of canonical paths for all currently attached sources without echoing to the Console.
- [ ] Unit and `TestApp` + CPython tests cover relative, nested-relative, outside-directory absolute, wrong-directory rejection, unsaved-document rejection, and `cv.sources()`.
