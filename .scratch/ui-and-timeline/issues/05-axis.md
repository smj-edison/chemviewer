# 05: The axis

**What to build:** The axis can be frame, time or any monotonic column, chosen at its left end (C4).

**Blocked by:** 04

**Status:** resolved

- [x] A time in an unconfirmed unit can't be the axis, and the menu says why
- [x] `axis.zig` tests: coordinate to frame and back, floors, ties, non-monotonic columns refused with the first offending row
- [x] The menu greys what can't be an axis, with why
- [ ] Ticks and the readout carry the unit; the frame field keeps the whole frame, the exact coordinate beside it
- [x] Zoom, marks and scrubbing work in every coordinate
- [x] `--axis NAME` for screenshots

## Answer

src/data/axis.zig (`Coordinate`, `Axis`), src/data/window.zig (the least to show), src/data/envelope.zig, src/app/plot.zig (menu, ticks, strip), src/app/lanes.zig, src/app/timeline.zig (fields). D29.

Open, changed by the user: the frame field takes and shows fractions of a frame. The unit is in the axis's name and beside the field, not on each tick. Frames between two samples are spread evenly on the axis, marked "estimated"; for a day they were all at the sample's place.

After the review: the playhead's fraction stayed when another file was opened; only samples in the trajectory have to go one way; crowded frames can be zoomed apart; numbers set by hand don't stretch the axis; `--window` with `--axis`; values from before the axis's first sample; estimates called samples; the strip follows a resting playhead; PLUMED's unit is looked for in the background. While energies are scanned, the plots on a variable's axis catch up in hundredths.

Left: a PLUMED log with more than 64 KB before its first "PLUMED:" line isn't recognised. The slowest pass of `resolve` on the test run was 31 ms at the last timing, 18 ms before; drawing wasn't timed.

Seen failing first: the review's tests of the file opened meanwhile, the way inside the trajectory, numbers by hand and estimates. Others came with their code. The menu, fields, and drawing have no tests.
