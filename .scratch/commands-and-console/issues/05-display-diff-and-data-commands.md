# 05: Display, diff, and data commands

**What to build:** Route remaining viewer controls through the shared `Command` dispatcher: diff (`diff_ref`, `clear_diff`, `ref_bonds`, `overlay`), display and camera (`style`, `theme`, `backdrop`, `atom_numbers`, `fit`, and verbose-only `orbit`, `pan`, `zoom`), and timeline/data (`mark_range`, `clear_range`, `attach_data`, `add_lane`, `set_axis`, `view_window`).

**Blocked by:** 03: Console panel and core commands

**Status:** ready-for-agent

- [ ] Diff, display, timeline range, and data panel actions route through the shared dispatcher and echo runnable Python in the Console
- [ ] Camera moves (`orbit`, `pan`, `zoom`) are never echoed when `Verbose` is off, and are echoed when `Verbose` is on; hover is never echoed
- [ ] Calling each of these commands from Python updates the viewer identically to the UI and validates bad enum/variable names with clear Python exceptions
- [ ] `TestApp` + CPython tests cover diff, display, range, data/lane/axis commands, and `Verbose` camera filtering
