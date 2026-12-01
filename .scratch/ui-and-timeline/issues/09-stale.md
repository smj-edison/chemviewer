# 09: Stale values

**What to build:** Editing a frame marks what was computed for it as stale, until the edit is undone. Nothing stale is saved or copied.

**Blocked by:** 03

**Status:** resolved

- [x] Stale rows look different without relying on colour, and the readout says "(stale)"
- [x] The inspector shows an edited frame's file energy as "(stale)" instead of hiding it
- [x] The mark's tooltip says which step made it so, with "Go to" (T5)
- [x] Undo, redo and revert update it at once; tests with the edit session
- [x] Saving and copying an edited frame write no energy, as now (test)
- [x] Anything combined from stale values is stale (a test on the rule; nothing combines yet)

## Answer

src/data/stale.zig (the rule: a sample is stale if the frame it is at is edited; anything combined from a stale value is stale), src/edit.zig (`Mark` names the last step that edited its frame and how many there are), src/app/lanes.zig and src/app/plot.zig (stale samples dashed with hollow dots, "(stale)" beside the value box and in the tooltip), src/app/App.zig (the inspector's "E (stale) ="). D32.

"Go to" is clicking the mark, which moves the playhead there; the tooltip says so. Where there are more rows than pixel columns the curve is drawn as min/max per column and stale rows aren't told apart; the edited frame's mark above the axis still shows.

After the review: the mark's tooltip no longer says Ctrl+Z undoes the frame's last step, since undo goes across frames; it gives the step and how many are in the history.

Seen failing first: unknown. The tests and the code were committed together in d6f3a4e, in an earlier session. Left untested: drawing, and the inspector's line.
