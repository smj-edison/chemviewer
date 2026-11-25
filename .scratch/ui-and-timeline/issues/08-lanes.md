# 08: Arranging lanes

**What to build:** Lanes with several series, resized, collapsed and reordered; the panel grows to about two thirds of the window and scrolls. *Changed by the user: one variable per plot (see Comments).*

**Blocked by:** 03

**Status:** ready-for-agent

- [ ] `layout.zig`: move a series, split it off, share rules; headless tests
- [ ] Dragging a series shows where it would land before it is let go
- [ ] A new series gets its own lane, with a suggestion to share one of the same unit and source
- [ ] At most a left and a right y axis, coloured like their series, readable with any colour vision
- [ ] Lane heights, collapsing and the panel height; the energy lane is first and can be collapsed
- [ ] Playhead and reference on every lane; unreadable and edited frames on the axis
- [ ] The view's clicks and the fit follow the panel's height

## Comments

2026-11-25, the user: sharing a plot between variables is dropped, as too complicated for too little gain. With it go moving and splitting variables, dragging them, suggestions to share, and second y axes (the first four criteria). Left: heights, collapsing, the panel's height, marks on every plot, and the fit.
