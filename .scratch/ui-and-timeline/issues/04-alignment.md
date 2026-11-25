# 04: Units, and alignment with evidence

**What to build:** Sources are lined up by energies, or by the clock of one that is (C1), and say so. The user can change the rule and its numbers, and confirm. Time units come from MDLogger's header and plumed.log or plumed.dat (C3), else "unknown", editable.

**Blocked by:** 03

**Status:** resolved

- [x] Units are read from the test run's plumed.log (fs) and md.log (ps), and agree after conversion
- [ ] plumed.log missing, unreadable, without a unit, or disagreeing with plumed.dat: the unit is unknown, the source asks for it in place, and the data is shown meanwhile (tests for each)
- [x] An unknown time unit must be confirmed before it is used to align
- [x] `align.zig` tests: exact, offset start, cut-off ends, rounded energies, constant energies, too few rows, one wrong row, no energies
- [x] The test run: md.log by energies at 10 frames per row; COLVAR and HILLS through its clock; none by equal spans
- [x] The evidence is in words ("8 of 8 energies match, 10 frames per row"; "guess: equal spans")
- [x] Every lane whose source isn't confirmed says so, with Confirm beside it (T4)
- [x] Editing the ratio or offset redraws at once and can be undone to the proposal
- [x] A proposal made while energies are still being scanned is upgraded, never after confirming

## Answer

src/data/align.zig (energies, clocks, guesses), src/data/units.zig (PLUMED's units), src/data/attached.zig (`resolve`, the choice between them), src/data/window.zig (the axis past the trajectory), src/app/data.zig and lanes.zig (unit, position, Confirm, hatching: 03's open criterion). D28.

Open, changed by the user after closing: files aren't known by their names but by their contents, so any PLUMED log or input beside the data counts, and all that say a unit must agree. One that can't be read says nothing. That data is shown meanwhile is tested for a missing unit only.

Checked on the test run with a temporary test, not kept: md.log 64 of 64 energies at 10 frames per row; COLVAR at 10 and HILLS at 20 from frame 21, by its clock. The slowest pass took 18 ms on the UI thread.

Up to 64 spread rows are compared, so a wrong row between them isn't seen. A guess by equal spans reads "same start and end as the trajectory". After the first version: typed numbers confirm (the user). After the review: a crash with fractional offsets, logs of which only a stretch is the trajectory, numbers with a fixed count of digits, rules picked from the menu keep up with the evidence, Confirm always in reach.

Seen failing first: fractional reach, the stretch of a log, digits of skipped lines. The other tests came with their code. Buttons, menus and fields have no tests.
