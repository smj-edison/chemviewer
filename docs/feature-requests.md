# Feature requests

Ideas noted while using the viewer. Status notes in *italics* are added when
something is picked up.

- [x] Option to show atom numbers
  *View > Atom numbers or N (`--atom-numbers` on the CLI). 1-based, with a
  halo; labels are hidden by atoms in front of them (fading when partly
  covered); skipped above 5000 atoms.*
- [x] Timeline scrubbing should update immediately instead of waiting for scrubbing to stop
  *Couldn't reproduce headlessly: a scripted scrub updates on the next loop
  iteration for the in-memory IRC log and keeps up with metad.traj. Two
  latency fixes are in: frames are requested the moment the timeline moves,
  and the background energy scan yields every 32 frames instead of 256.
  If it still lags, note the file, whether it's a debug build (`zig build
  run`) or `-Doptimize=ReleaseFast`, and whether it's the slider or the
  energy plot.*
  *Confirmed gone by the user, 2026-11-24.*
- [x] Double click on bond to toggle being ignored
  *Double-clicking a bond toggles its cut (same as X). Clicking a bond selects
  only the bond, not its atoms.*
- [x] Moving a group based on a reference atom should always move relative to the
  first selected atom (I ran into an issue where I 1. selected an atom, and 2.
  used a lasso selection, but the lasso selection didn't rotate relative to
  the first selected atom.)
  *Revised after discussion: a single selected atom is the base. Alt-dragging
  an unselected atom swings its branch around it. Alt-dragging a selected atom
  moves the whole selection about its centre, so a pasted fragment always
  moves as one piece. An explicit pivot (e.g. Alt+click) could be added later
  for groups that bonds can't separate.*
- [x] Design theme with color-blind awareness. For example, single to double
  to triple gradient should increase in brightness, so both color blindness
  and converting to grayscale work (the latter is common in publication).
  *Bond gradients done on the kurzgesagt-style branch: in both themes the
  lightness moves steadily away from the background from no bond to triple
  (light: darker, dark: brighter), so order reads from lightness alone in
  greyscale and for any colour vision; a unit test enforces it. On a light
  background "brighter = stronger" would reverse against the fade of weak
  contacts, hence darker.*
  *Element colours re-chosen by simulating protanopia, deuteranopia and
  tritanopia (Machado et al. 2009) and maximising the worst-case OKLab
  distance between elements that bond, within each element's familiar hue.
  Bonded pairs (Au-P, Au-S, C-N, C-O, O-P, ...) now stay apart in all four;
  before, Au-F, C-Cl (tritanopia) and Au-S were near-identical. Remaining
  close pairs are rare neighbours: Cl-F, N-I, O-Br, Au-F. Comparison
  renders: renders/colorblind/.*
- [x] Shift right-click and shift-middle click should match shift left-click
  (e.g. panning)
  *Shift with any button pans (Shift+middle already did, since middle pans).
  With Alt, Shift+right now translates the group too.*
- [x] Get rid of plus and minus buttons for adjusting bond and angle lengths
  *Removed; type a value and press Enter.*
- [x] Single clicking bonds doesn't make sense, in fact the concept of selecting
  bonds doesn't really make sense. The only affordance they should have is double
  clicking to have them cut. The cut checkbox doesn't make sense either anymore.
  *Bonds can't be selected any more: a single click on a bond does nothing,
  a double click cuts or restores it. The cut checkboxes, the X key and the
  Edit > Cut / restore menu item are gone; Edit > Restore all cut bonds stays.*
- [x] IRC files aren't read based on normal convention, e.g. the peaks should
  meet at the middle, and then get lower as the energy profile travels left
  or right along the reaction coordinate.
  *Gaussian IRC logs now run reverse endpoint, TS, forward endpoint, as in
  Gaussian's summary table. Geometries that aren't path points (such as the
  endpoint printed again at the end) are dropped. The plot is still by frame,
  so the TS is off-centre when the two paths differ in length.*
- [x] When there's only a few frames (like 6), the timeline line desynchronizes
  from the energy line.
  *The energy line, playhead and mouse now share one mapping from frame to x,
  and short files are drawn as a line through the frames.*
- [x] Make space the default background. Also have a "none" background.
  *Display > Background: None / Space / Cells, replacing the pattern checkbox
  (`--backdrop none|space|cells`).*
- [x] Discussion point (not settled but I want to remember it): do we need
  a timeline slider as well as the energy timeline? It might be simpler to
  just have the timeline, along with a frame count above/below. That way the
  frame number could also be copied.
  *Settled: the slider is gone. The frame number is a field next to the play
  buttons: type a number and press Enter, or select and copy it.*
- [x] Right-click scrubbing moves one frame per-pixel. Maybe wrap mouse around?
  *There was no right-click scrubbing, so this is read as a request: right-drag
  on the energy plot moves one frame per pixel. The pointer is hidden
  and captured while dragging (Wayland can't wrap it), so the screen edge
  doesn't stop it. Not yet tried with a real mouse.*
- [x] Could you add a checkbox for "rotation lock", where when you go from
  one frame to the next, it finds the closest matching rotation, similar
  to the diff, but only for a single view?
  *"Lock rotation", next to Loop and Interpolate above the energy plot
  (`--lock-rotation` on the CLI). It matches each frame to the one shown when
  it was switched on, rather than to the previous frame, so a frame looks the
  same however you reach it. Interpolated playback used to swing between
  steps and snap back at each one; fixed.*
- [x] The UI contrast between the slider knob and the text isn't great.
  *Knob colours re-chosen in all four themes (light, dark, Aero light/dark):
  at least 4.5:1 against the text on top and 2:1 against the track. Comparison:
  renders/slider-contrast/compare.png.*
- [x] Make chemviewer installable with a desktop entry. I don't feel strongly
  about an icon, but it might be nice to have a glass rendering of something
  like H2O or CH4 to make it look distinctive. Could you also make an AUR
  build for it so I can install it on my computer, as well as upgrade it?
  *`packaging/aur/PKGBUILD` (chemviewer-git): `makepkg -Csi` installs, and
  again upgrades, from the latest commit on GitHub. Includes a desktop entry,
  a glass H2O icon and the .xyz/.gjf/.traj file types (.log, .inp and .out are
  too generic to claim). Not published to the AUR: that needs the user's AUR
  account, and the project has no license yet.*
- [x] Split Flat + checkbox into Flat and Flat+. Remove aero background. Double
  check contrast for all text for all themes. Make Flat's bigger atoms not quite
  as relatively big (the gold in particular stands out.) Also in the File
  section, why do you have the atom types with their atomic number? Shouldn't it
  just be the type of atom? The Display section should also be collapsable. Also
  what does the Unit Cell view do? Also using the UI scale slider is impossible,
  since the UI shifts while it adjusts. Wait until the user lets go before
  adjusting. The Mouse and Key section is also really hard to read, be sure to
  separate parts with enters.
  *Done, to be tried by hand: Flat and Flat+, gold in Flat 1.3x carbon (was
  1.65x), Aero without its sky, all text at least 4.5:1 (checked by a test),
  "34 C" in the element key (it was a count), File/Bonds/Display collapse and are
  remembered, "Unit cell box" says when there is none (it draws the periodic box),
  UI scale applies on release, Mouse & keys is a table. Agreed in
  `.scratch/ui-and-timeline/decisions.md`. Tried by the user 2026-12-01: good.*
- [x] Audit current UI design based on the principles in "The Design of Everyday
  Things." Make sure we have signifiers for standard things and progressive
  discoverability for others. Also make sure we avoid modes as much as
  reasonably possible.
  *Done: report and what was picked in `.scratch/ui-and-timeline/audit.md`.
  Findings 17 and T1 to T6 go into the timeline spec.*
- [x] Small visual glitch in Cel display style. If you look at the root where a bond
  joins with an atom, you can see a black halo around the bond, but it should appear
  to be a filled cylinder with the bond embedded inside of it.
  *Done: a bond's outline is not drawn over its own two atoms, and an atom's
  outline no longer pokes through bonds that enter from the side.*
- [x] Adjust mouse buttons with Alt. Alt + Left should translate, Alt + Right should
  rotate along the bond axis, and Alt + Center should rotate around the center atom.
  Also, when a single atom is selected, it should have a tooltip in the bar above
  the timeline where it describes what mouse button does what operation.
  *Done (D17): the bar shows the hint for every selection. Messages are inline
  in that bar and fade; refusals and errors are marked and last longer.*
- [x] Design discussion: I'd like to be able to have multiple values plotted in
  the timeline, both overlayed on one timeline, and with multiple timelines. I'd
  like to be able to ingest data from PLUMED log files, ASE dynamics logs, and
  such. This does mean that the scrubber will need to be based on time when more
  than one data source is there (or maybe have the smallest step size be based
  on the smallest step size of the combined data, but still allow for the, user
  to see things in terms of frames and edit the frame number.) This also means
  there needs to be a data ingestion interface, where someone could a folder,
  and/or multiple files. Then the data ingestion would have a tree view, with
  subsets of data under a tree branch (for example with PLUMED, you could select
  what types of data you want plotted.) Being able to reopen the ingestion panel
  should be easy later on, and so should organizing graphs. The timeline will
  probably also need a zoom feature. I have a feeling taking navgation ideas
  from video editors would be a good start.
  *Done 2026-12-01: spec and all 11 tickets in `.scratch/ui-and-timeline/` resolved;
  measured on the test run and on 8 lanes of a million points (D34).*
- [x] ~~Right dragging up and down in the molecule view is reversed.~~
  *Asked for in conversation, 2026-11-24; for later. Now up is closer.*
  It's actually super confusing to have scrolling up zoom in, but right clicking
  and moving up zoom out, so I've decided to keep it as is.
  *Won't fix, by the user's choice (triage 2026-12-01).*
- [x] Saving as an ASE trajectory (.traj), as well as XYZ.
  *Asked for in conversation, 2026-11-24; for later.*
  *Triage 2026-12-01: medium, ready for an agent; the reader exists, so writing is
  well defined.*
  *Done 2026-12-02: ULM v3 `.traj` streaming writer (`src/formats/traj.zig`) wired into
  `File > Save frame/edited frames/trajectory/range...`, the save dialog filter (defaulting
  to `.traj` when the open file is `.traj`), and CLI `--save OUT.traj`. Preserves cell,
  per-axis `pbc`, and energy (converting Hartree QM outputs to eV); verified with ASE 3.29.*
- [x] Search for constraint criteria. Look into lua or python integration? So
  you can use custom filters. Maybe lua would be better because of luajit and
  embedding, but also python is more familiar to computational chemists.
  Actually this could generalize to both search and plot for constraints. For
  example, I might want to get the min and max for a certain section and
  constraints. Or we could also use something like chemcraft's notation for
  constraints, "d(1-10)=2.5", "a(1-10-13)=130", etc. Definitely worth discussing
  this feature.
  *Triage 2026-12-01: large, needs a design session. Proposed start: Chemcraft-style
  notation as computed series on the timeline (the spec left room for them), then
  search and min/max over a range on top; scripting only if the notation runs out.
  Decided: notation lanes and "Find frames" (D37); scripting as FreeCAD does it, every
  action a command echoed as Python, with CPython later (D36). Specs to come.*
  *D36 done 2026-12-02: shared comptime `Command` schema (`src/commands.zig`), floating
  Console panel (`` ` ``) echoing UI actions as runnable `cv.*` Python, runtime-loaded
  CPython 3.9+ Stable ABI worker thread (`src/python/`), fast `frame=` queries, and
  CLI `--python`, `--script`, and `--repl` over `stdin`/`stdout` (all 7 tickets under
  `.scratch/commands-and-console/` resolved). D37 done 2026-12-09 on
  `feat/computed-and-find` (all 6 tickets under `.scratch/computed-and-find/` resolved:
  document-relative source paths & `cv.sources()`, worker-side `_CvFrame` & embedded
  Python DSL scanner, computed variable lanes + one-click `Plot`, `Ctrl+F` Find panel
  + coalesced match ticks + `]`/`[` & `F3`/`Shift+F3` stepping + filtered lane min/max,
  saving matches to XYZ/`.traj`, and `recall` v2 persistence).*
- [x] Fit to selected.
  *Triage 2026-12-01: small. No new key: F (and Fit to view) fits the selection if
  anything is selected, else the whole structure.*
- [x] Lock rotation should work with scrubbing as well.
  *Triage 2026-12-01: small; check first what scrubbing does to the lock now.
  Found: not scrubbing; fitting every atom swings the view where the molecule changes
  shape (frames 7690-9090). Decided: hold the selected atoms still, else a robust fit
  (D35). Done 2026-12-01: the selection is held still. The robust fit made it worse on
  this run (125° jumps) and was dropped; pulling toward the last rotation halves the
  swing but makes the view depend on the path: for the user to decide.*
- [x] Ctrl + Shift + N opens a new window.
  *Triage 2026-12-01: small: starts a second chemviewer process (with a copy of the
  environment: see the KDE fix). The remembered file is already written safely by
  several windows.*
- [x] Fit to view should account for open menus.
  *Done 2026-11-25: fitting puts the molecule in the middle of what the timeline,
  the inspector, the Data and Diff panels and the menu bar leave free.*
- [x] Text contrast for atom numbers on atoms isn't great, ideas for how to make
  it easier to read with so many different atom colors?
  *Triage 2026-12-01: medium. The user leans to a small rounded label behind each
  number; try that first (the other idea: black or white text by the atom's
  lightness, with a halo).*
- [x] IRC convention is to have the more dramatic drop in energy go to the right.
  It also has the cursor start at the highest point. It would also be nice if it
  had a marker marking the highest point.
  *Done 2026-11-25 for Gaussian IRC logs, with timeline ticket 07: the larger total
  drop goes to the right, they open at the highest point, and a triangle marks it.*
- [x] I'd like to be able to select a range in the timeline, and export just the
  selection as XYZ.
  *Triage 2026-12-01: medium. Shift+drag on the timeline selects the range (it was
  taken out once, for plots, so check what it does now); then "Export range...".*
- [x] Have an ability to "freeze" all current bond assocations and strengths, so
  when you change the reaction coordinate you can see whether those previous bonds
  still make sense. A "frozen topology from reference frame checkbox."
  *Triage 2026-12-01: medium. The reference frame's bonds are drawn on every frame
  with exactly the colours (character) they had there; only their shape follows the
  atoms. Probably tied to the diff reference.*
- [x] Negative FPS to go backwards instead of forwards.
  *Triage 2026-12-01: small.*
- [ ] Ability to trial PLUMED constraints.
  *Triage 2026-12-01: needs info: what "trial" means; probably related to the
  constraint search above. Decided: a PLUMED panel for prototyping input, with values
  and bias energies for the frame and a graph of a bias against its argument; PLUMED
  linked in statically (D38). Spec to come.*
- [x] Chemviewer fails to open when opened from KDE start menu (it seems to be hanging?)
  *Fixed 2026-12-01: SDL removes the XDG_ACTIVATION_TOKEN Plasma passes, which left a
  hole in the environment Zig's I/O had kept; the first log line panicked, and the
  panic handler hung. The environment is scanned before SDL starts now. Reproduced
  and checked headless; to be checked from the menu once the package is rebuilt.
  Pushed 2026-12-01.*
- [x] Tooltip in the timeline view should show the title for each step in the multi-step
  xyz file (is this already the case?)
  *Triage 2026-12-01: small. It isn't: the comment line is read and kept, but not
  shown.*
- [x] Data dialog should open in top-right corner if there's room.
  *Triage 2026-12-01: small.*
- [x] Open window with full window size
  *Triage 2026-12-01: small. Follow the window manager if it remembers the size;
  otherwise start maximized. Decided: remember size and maximized state ourselves,
  maximized the first time; KWin's session protocol when SDL supports it (D35).*
- [x] Report units for bias when present (such as metad.bias, which should show something
  kcal/mol if that's what the bias is in)
  *Triage 2026-12-01: small. The energy unit is already in what is read of
  plumed.log, but only the time unit is used; PLUMED's default is kJ/mol.*
- [x] Instead of suggesting related files in the bar above the timeline, open the data viewer.
  *Triage 2026-12-01: small. Replaces the bar line (ticket 10, D33): the Data panel
  opens with them under "Found", once per trajectory, never attached by themselves.*
- [x] Timeline tooltip doesn't show units for things from COLVAR, and nor does
  "E = ..." in the inspector.
  *Done 2026-12-09: timeline tooltip now displays `lane.source.unitOf(lane.column)` for attached
  data lanes (widened to `40 * fs` so units don't wrap), Inspector shows `E (<unit>) =` using
  `d.format.energyUnit()`, and `units.zig` now detects PLUMED length (`Å`/`nm`/...) and angle
  (`rad`) units for declared `DISTANCE`/`RMSD`/`POSITION`/`ANGLE`/`TORSION` labels.*
- [x] Don't reconfirm if already confirmed when opened last time data ingestion.
  *Done 2026-12-09: clicking Confirm (or `cv.confirm_alignment`) now persists recall immediately
  instead of waiting for close, and reopening a trajectory whose data was already offered rescans
  companion files silently for `+ Data` without re-opening the Data panel.*
- [x] Don't start with python console open by default.
  *Done 2026-12-09: `console_open` defaults to `false` and remembers whether you leave it open.*
- [x] Fit to view based on open panels on start.
  *Done 2026-12-09: moved `fitIfAsked()` out of pre-UI `App.update()` into post-UI `App.refresh()`
  so startup fitting sees the real panel rectangles recorded by `drawUi()`.*
- [x] Fit to view seems broken, isn't accounting for timeline position.
  *Done 2026-12-10: `fit_room.of` previously skipped any panel crossing both viewport midpoints, which dropped tall timelines (>= 50% height, including default 4+ lane layouts or dragged timelines). Edge-anchored panels spanning the centre now still bound their side, and `least` was lowered to `0.15` for accurate framing.*
- [x] Panning also feels a bit off, but tbh it does with most editors. Is there an algorithm
  that implements panning particularly nicely? Or maybe to communicate to the user where
  it's rotating around? Also, dragging the timeline up should also pan up to readjust the viewport.
  Same goes for the other windows.
  *Done 2026-12-10: live viewport shifting (`App.trackPanelRoom`) tracks timeline/panel drags and toggles;
  grab-point panning (`Camera.panAtDepth`) locks the grabbed atom/bond depth 1:1 to the cursor;
  a subtle pivot crosshair (`measure.pivotCue`) shows `camera.target` while orbiting/panning/recentering
  and disappears immediately on release;
  double-clicking an atom smoothly glides the rotation pivot onto it without changing zoom.*
- [x] Shrinking should stop if there's no more room, not scroll more at the bottom.
  *Done 2026-12-10: clamped drag-scroll tracking (`layout.dragScroll`) to the dragged slot's actual clamped height so shrinking stops scrolling once `Slot.least` is reached; single-plot panel shrink stops at `Slot.least` without scrolling; disabled child scrollbars when content fits.*
- [x] Windows build is broken. (Shouldn't you test it under wine with Zig's builtin wine support?)
  *Done 2026-12-10: declared `LoadLibraryW`/`GetProcAddress` via `extern "kernel32"` in `src/python/abi.zig` for Zig 0.17, made Windows/Wine unit tests portable, and verified both `zig build -Dtarget=x86_64-windows-gnu` and `zig build test -Dtarget=x86_64-windows-gnu -fwine`.*
- [x] Do an audit of all text the user sees and tidy for consistency and brevity.
  *Done 2026-12-10: audited all `src/app/` panels, menus, tooltips, status messages, Help table, and
  CLI `--help`; standardized on British English, Sentence case, no spaces around `+` in shortcuts,
  consistent domain terms (`frame`, `plot`, `alignment`, `Console`, `stopped`), trailing periods on
  tooltips only, Unicode `Å`, human-readable error strings, `View > Data`, and a grouped stdout `--help`.*
- [ ] Titles of XYZ sections often contain info separated by key/value, could we extract
  that and plot it, using the same data ingestion interface?
  *Triage 2026-12-09: medium (needs design, best after Timeline `Series`/`Lane` seam — Candidate 1).*
- [ ] Open up multiple geometry files in the same window (design of this needs
  to be worked out).
  *Triage 2026-12-09: large (needs design interview: tabs vs overlay vs multi-doc workspace).*
- [x] Double-click in find menu on something like `d(2,5)` selects `d(` instead of `d` only.
  *Done 2026-12-09: added `ui.refineDoubleClickSelection` to Find, Computed expression, and
  Console inputs so double-clicking stops at `[A-Za-z0-9_]` token boundaries.*
- [ ] Open a folder instead of a file.
  *Triage 2026-12-09: medium (needs design: open trajectory + companions, or pick among multiple geometry files in a folder).*
- [x] Diff menu needs to open bigger.
  *Done 2026-12-09: Diff panel now opens at `30 * fs` × `17 * fs` (clamped to viewport) so controls
  and RMSD/Max readouts fit cleanly without scrollbars once a reference is selected.*
- [x] Dark mode for space is a bit too visually distracting, contrast of background should
  be similar to contrast of light mode.
  *Done 2026-12-09: derived dark `backdrop()` tones in OKLCh to match light mode's calm ΔL and
  low chroma (enforced by unit test; verified via `renders/ux-batch/dark-space.png`).*
- [x] Main README needs cleaning up, and should emphasize the features most applicable to
  the user.
  *Done 2026-12-10: rewrote `README.md` to lead with supported formats, concise user-facing highlights
  (including Find, computed variables, pivot/panning, and embedded Python), grouped shortcut tables,
  practical CLI/scripting examples, and a trimmed build-from-source section.*
- [x] Find menu takes a while to run for large trajectories, is this necessary or unnecessary
  overhead?
  *Done 2026-12-09: profiled on 10k frames × 500 atoms (85 MB XYZ / 116 MB `.traj`) and found
  88–99% was unnecessary eager full-frame parsing. Added lazy frame loading, `FrameStream` energy
  snapshot reuse, `Source.loadAtomPositions` per-atom reads, and fast `.traj` header parsing:
  streamed XYZ scans sped up 22×–65× (2.1s → 33–95 ms) and `.traj` scans 1.4×–8× (155–222 ms → 26–116 ms).*
- [ ] MCP integration?
  *Triage 2026-12-09: large (needs design). Could ride cleanly on `dispatch.zig` + CLI/socket or stdio JSON-RPC.*
