# 10: Finding it again

**What to build:** Opening a trajectory brings back its data, alignments, lanes, axis and window. Files beside a trajectory are offered. Reload reads again.

**Blocked by:** 05, 08

**Status:** resolved

- [x] Kept in the app's config by path, size and modification time; never in the data's directories
- [x] A missing file keeps its place, with "Locate..."; a changed one is marked and its alignment is unconfirmed again
- [x] Offered files are one line in the bar, once per trajectory, and never attached by themselves
- [x] Reload keeps the columns and lanes that still exist, and says which don't
- [x] Damaged or old config is ignored, as for settings; a failed write is tried again (tests)
- [x] Scripted runs neither read nor write it

## Answer

src/data/recall.zig (what is kept of a trajectory, its text form, and `Keeper`, which writes the file whole and keeps what it couldn't write), src/app/recall.zig (capturing on close, restoring on open, Reload, Locate), src/app/data.zig (missing files in the Data panel with Locate... and Forget; the offer in the bar), src/main.zig (`remembered` beside `settings`; not for --screenshot, --profile or --replay). D33.

Also brought back: the energy plot's height, collapse and fitted scale, each lane's, the panel height and units the user chose. Files are attached by their absolute path. Reload (File menu, F5) asks about unsaved edits first, keeps the frame, and keeps confirmed positions confirmed; opening again doesn't (D33). If the trajectory itself changed, every data file's position is unconfirmed. When something is missing or changed, the Data panel opens. The offer counts as made once it is shown, answered or not.

After the review: a changed trajectory unconfirms all of its data.

Seen failing first: the keeper's test (a failed write freed what it kept to try again) and the reload test (what was captured pointed into the closed document). The rest came with their code. Checked by screenshot, with the config in a scratch folder: the offer in the bar and a missing file in the Data panel. Left untested: the dialogs, and that scripted runs don't remember (main.zig).
