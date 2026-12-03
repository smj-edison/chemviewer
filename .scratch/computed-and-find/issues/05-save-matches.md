# 05: Save matching frames (XYZ & .traj)

**What to build:** Allow users and scripts to export only the frames matching the active Find filter as XYZ or ASE `.traj` through the existing streaming atomic save pipeline — via **Save matches...** in the Find panel, `File > Save matching frames...`, and `cv.save(path, what="matches")`.

**Blocked by:** 04 (Find frames, timeline match ticks, stepping, & filtered lane stats)

**Status:** ready-for-agent

- [ ] The streaming save state machine supports saving an explicit list of matching frame indices (applying edits from the edit session and omitting energy on edited frames per D32, just like range/all saves) to both XYZ and ASE `.traj`.
- [ ] **Save matches...** button in the Find panel and `File > Save matching frames...` in the File menu open the save dialog (enabled when at least one match exists) and write only matching frames in frame order.
- [ ] `cv.save(path, what="matches")` is wired into the `Command` schema (`SaveWhat.matches`), strictly errors when no matches exist, waits for the atomic save to finish, and echoes from the UI.
- [ ] Unit and `TestApp` + CPython tests verify saving matching frames to both `.xyz` and `.traj` (frame count, edited coordinates, preserved order, strict error when empty) and exhaustive `Command` round-trip passes.
