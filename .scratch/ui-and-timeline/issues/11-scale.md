# 11: The whole test run, at full speed

**What to build:** A check of everything on `mlip/snapshot` and on 8 lanes of a million points, with fixes for what it finds.

**Blocked by:** 04, 06, 07, 08, 09, 10

**Status:** resolved

- [x] The spec's "Done when" holds
- [x] `--profile` covers the timeline; release build, 8 lanes of a million points, display rate while panning, zooming and playing
- [x] No UI frame over 50 ms while files are read (measured)
- [x] Memory use is written down
- [x] Two-axis review since the spec, and its findings handled
- [x] README, help table, DECISIONS and GLOSSARY are up to date

## Answer

`--profile FRAMES` with `--lane`s times the timeline (src/main.zig, `TimelineProfile`). Numbers are in D34. In short, release build at 1600x1000:

- **The test run:** md.log lines up by matching energies (10 frames per sample); COLVAR (10) and HILLS (20, from frame 20) line up by md.log's clock. No hand edits. 220 fps panning, 474 zooming, 226 playing. The slowest frame while reading was 9 ms, and peak memory 55 MB.
- **8 lanes of a million samples:** 110, 206 and 155 fps. The slowest frame while reading was 34 ms, and peak memory 131 MB. Median UI time per frame stays under 7 ms.

Fixes found by measuring: matching energies took a million values per UI frame (8 to 15 ms), now 200,000; `Pyramid.range` goes through a stretch's ends value by value. Panning went from 74 to 110 fps.

The review since the spec (Standards and Spec in parallel), and what was done:
- Spec: choosing "unknown" as a unit wasn't the user's choice (a unit found later replaced it), and it couldn't be remembered. Fixed, with a test. "Zoom ... by keys": + and - now do it, with a test. `--lane` wasn't recorded anywhere: it is now, in D34.
- Standards: Locate could attach a file and lose some of its lanes when out of memory; now all or none. The exit flush logs its error. "points" became "dots", and the glossary's Source, Stale and Remembered were updated. The repeated refusal messages of attaching are one function.
- Left as they are, as judgement calls: logic in src/app (plot.State, data.State, recall's capture), which TestApp tests cover at app level; out-of-memory tests for restore; the `[2]f64` windows and scales; `curve`'s 14 parameters; main.zig holding the CLI, recording and profiling. Worth a refactoring ticket if they start to hurt.

Left untested: the profile itself (main.zig).
