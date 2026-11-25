# 08: Arranging lanes

**What to build:** Lanes with several series, resized, collapsed and reordered; the panel grows to about two thirds of the window and scrolls. *Changed by the user: one variable per plot (see Comments).*

**Blocked by:** 03

**Status:** resolved

- [ ] `layout.zig`: move a series, split it off, share rules; headless tests
- [ ] Dragging a series shows where it would land before it is let go
- [ ] A new series gets its own lane, with a suggestion to share one of the same unit and source
- [ ] At most a left and a right y axis, coloured like their series, readable with any colour vision
- [x] Lane heights, collapsing and the panel height; the energy lane is first and can be collapsed
- [x] Playhead and reference on every lane; unreadable and edited frames on the axis
- [x] The view's clicks and the fit follow the panel's height

## Comments

2026-11-25, the user: sharing a plot between variables is dropped, as too complicated for too little gain. With it go moving and splitting variables, dragging them, suggestions to share, and second y axes (the first four criteria). Left: heights, collapsing, the panel's height, marks on every plot, and the fit.

## Answer

src/data/layout.zig (heights, collapsing, the panel, dragging), src/app/plot.zig (edges, the energy's pyramid), src/fit_room.zig and src/render/Camera.zig (`shift`: the fit in the middle of what panels leave free). D31.

Not done, by the user's choice: the first four criteria (sharing plots). Edges are dragged by their top, since the panel hangs from the window's bottom; double-click resets. Along the way, at the user's request: the energy's min/max pyramid (zooming on the test run from 38 to 8 ms in debug), View > Frame times (F12), and --record / --replay.

After the review: the menu's and the inspector's Fit to view now wait for every panel; replayed keys carry their modifiers; replays are compared whole, and idle as the recording did; the startup timeout pauses only while a replay plays; a drag ends if its plots or file change; the two thirds count the whole timeline; a collapsed energy says its unit and staleness; energies of frames loaded ahead of the scan are drawn as dots.

Seen failing first: the dragging test, and the fit's room (two expectations of mine were wrong, not the code). The rest came with their code. Left untested: drawing, the replay loop in main.zig, and running out of memory while taking energies.

