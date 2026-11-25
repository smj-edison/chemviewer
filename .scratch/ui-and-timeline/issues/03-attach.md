# 03: Attach a table and plot a column

**What to build:** "+ Data" on the timeline, a menu item, `--data FILE` or a drop attaches a PLUMED, MDLogger or generic table. A tree of source > columns with checkboxes; a checked column gets a lane under the energy. Lined up by frames per row (rules 3 and 4 only), marked unconfirmed.

**Blocked by:** 02

**Status:** resolved

- [x] `table.zig` reads the three kinds; tests cover every case in the spec's Testing section
- [x] Reading runs in the background, is cancelled on close, and the lane fills as it goes
- [x] `pyramid.zig`: min and max agree with the raw rows at every level (test on random data)
- [x] PLUMED columns are grouped by the part before the dot; the trajectory's energy is in the tree
- [x] A folder offers its recognised files; a file that isn't recognised says why, in the bar
- [x] A dropped structure file still opens as a structure, a data file attaches
- [x] Skipped rows are counted on the source; on a rewind later rows win, and it says so
- [ ] Rows past either end of the trajectory are hatched (C2)
- [x] Each lane names its source (T6); hovering reads every lane at that point
- [x] HILLS are points, the rest lines, switchable

## Answer

src/data/table.zig (the three kinds), src/data/attached.zig (background reading, readings), src/data/pyramid.zig, src/data/align.zig (frames per row), src/app/data.zig (attaching, offers, the panel), src/app/lanes.zig (drawing). D28.

Not met: hatching rows past the trajectory, since the axis ends at the last frame; the panel counts them instead. Left to 04, as is HILLS being one row early. Resizing lanes is 08, though scrolling came forward from it. Lane bookkeeping stays in app/data.zig: the review would have it headless.

After the review: unrecognised and failing files say so in the bar; MDLogger's stress columns; pipes and folders of many files; a failed file's rows stay in place; a NaN time no longer hides a rewind; the last row in view counts; SET lines are kept; a dialog's answer isn't for a file opened meanwhile.

Seen failing first: the review's `rowsTo` test (didn't compile) and the app test of failing attachment, which found that running out of memory made a file look like no data. Which of the others were seen failing isn't recorded here. Dialogs, dropping, panel clicks, and the wheel and drags over value boxes have no tests.
