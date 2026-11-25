# 07: The reaction coordinate

**What to build:** A Gaussian IRC log offers its reaction coordinate as an axis. Stepping and playback follow the path; the frame field shows the file's number.

**Blocked by:** 05

**Status:** resolved

- [x] Read from the log together with the points `Irc` already orders; reverse is negative, the TS is 0
- [x] Tested on cut-down, made-up pieces shaped like the user's IRC logs (none of their data in the repo): forward and reverse, reverse only, an unfinished path
- [x] A log whose frames don't all have a coordinate doesn't offer it, and the menu says why
- [x] The file's number and the place on the path are both readable, and labelled

## Answer

src/formats/gaussian.zig (`Irc`), src/path.zig, src/core/structure.zig (`PathPoint`), src/app/plot.zig (menu, marker), src/app/App.zig (opening, inspector). D30.

Beyond the ticket, by the user: the larger drop in energy goes to the right, files open at their highest point, which is marked, and the coordinate is the axis at once, with its unit. A flipped path runs from + to -. The frame field has the place on the path; the file's point and geometry are in the inspector.

Checked on the user's seven logs: all frames have a coordinate, and both ends agree with Gaussian's summary in the six that have one. A reverse-only log is known by its route, or by the line at the path's end; no real one was at hand.

After the review: paths that turn back are greyed with the reason; reverse-only logs cut short; the flip without point 0's energy; `--window` in frames; edited frames' coordinates marked stale.

Seen failing first: the review's parser cases, of which the first stopped the test. The others came with their code. Drawing and the menu have no tests. Left: one highest point for several paths in a file.
