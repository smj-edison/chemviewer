# Decisions log

Short records of choices that shape the code, newest last.

### D1 — SDL3 + OpenGL 3.3 + Dear ImGui (cimgui)
SDL3 handles windowing, input, the GL context and native file dialogs, all
through a plain C API. Dear ImGui is the de-facto immediate-mode GUI. It's C++,
but cimgui wraps it in a C ABI, and Zig's toolchain compiles the C++ without
trouble. The alternatives were raylib + raygui (simpler, but weaker UI widgets
and less rendering control) and Nuklear (pure C, but a less capable UI). Both
were rejected. OpenGL 3.3 is enough for instanced impostor rendering and
runs on Linux, Windows and (deprecated but working) macOS.

### D2 — Pinned C/C++ sources via `build.zig.zon`
cimgui and imgui are fetched by hash and compiled by `build.zig`: no system
package, no git submodules. cimgui is pinned to a commit whose generated bindings
match the pinned imgui commit (cimgui's `imgui` submodule pointer). To upgrade,
bump both together. SDL3 is currently a **system** library (`pkg-config sdl3`).
A Windows build will switch to a vendored SDL3 package.

### D3 — translate-c in the build graph
All C headers are included from `src/c.h` and translated once by
`b.addTranslateC`. Zig code imports the result as `@import("c")`.

### D4 — Core module is pure Zig
`src/root.zig` (module name `chemviewer`) contains formats, structure, bonds
and alignment. It has no C dependencies, so tests run fast and headless.

### D5 — All file access through `std.Io`
Files are opened with `Io.Dir.openFile`, read with `File.readPositionalAll` /
`File.Reader`, and concurrency uses `io.concurrent`, `Io.Queue`, `Io.Mutex` and
`Io.Event`. No `std.posix`, which keeps Windows reachable. Parsers take byte
slices or `*Io.Reader`, not files, so they're trivially testable.

### D6 — Positions are f32 in memory, f64 while parsing
Double precision matters for parsing and alignment math. For display and cache
footprint, f32 is plenty: a 10⁶-atom frame is 12 MB instead of 24 MB.
Alignment converts to f64 internally.

### D7 — ASE .traj = ULM v3 only
The modern ASE trajectory format is ULM (`- of Ulm` magic). The legacy
pickle-based `.traj` from ASE < 3.10 is not supported. Frame 0 carries
`numbers`, `pbc` and `cell`; later frames inherit them unless overridden.

### D8 — Stream requests use a "latest wins" slot, not a queue
`FrameStream` keeps one `wanted` index under an `Io.Mutex` and wakes the
worker with an `Io.Condition`. When scrubbing, only the newest position
matters, and a queue (`Io.Queue`) would pile up stale requests. The worker
serves, in order: the wanted frame, prefetch in the scrub direction, then a
background energy scan (`Source.loadEnergy` reads only metadata, e.g. a traj
item's JSON). Shutdown is `Future.cancel`: the worker's `Condition.wait` is
the cancelation point.

### D9 — C shim for ImGui context / IO
translate-c demotes `struct ImGuiContext` to an opaque type (one of its fields
can't be translated) but still emits `[*c]ImGuiContext` pointers, which Zig
rejects. Any Zig reference to `igCreateContext`, `igGetIO`, or `ImGuiIO` fails to
compile. `src/cshim/imgui_shim.c` wraps the few calls we need
(`cvImGuiCreateContext`, `cvImGuiWantCaptureMouse`, …). The rest of the cimgui
API is used directly. Revisit when translate-c handles this.

### D10 — Headless screenshots for verification
`--screenshot` renders the requested frame (optionally with a diff reference)
and writes a PNG via SDL's encoder and `Io.Dir.writeFile`. With
`SDL_VIDEO_DRIVER=offscreen` this needs no display, so rendering can be
checked from CI or a sandbox.

### D11 — UI scale = content scale only
SDL's display scale is pixel density × content scale. The ImGui SDL3 backend
already handles pixel density (framebuffer scale, fonts rasterised at full
resolution), so the style and fonts are scaled by the content scale only, times
a user "UI scale" from the View menu. Scaling by the full display scale made
the UI 1.5× too large on Wayland at 150%. Panel sizes are in multiples of the
font size, and panels are re-placed when the scale changes.

### D12 — Perceptual bond palette (OKLCh) with snapping
Bond colours are interpolated in OKLCh, with lightness strictly increasing in
bond character, from the background (transparent) to bright triple bonds. A soft
staircase (`color.snap`) pulls colours toward whole bond orders without making
the mapping discrete. See docs/BONDS.md.

### D13 — Light theme and cel shading by default
The default look is a light theme with cel shading: three flat lighting bands
(anti-aliased with `fwidth`), no specular highlights, and dark outlines of
constant screen width. Sphere outlines are a slightly larger concentric sphere
ray-cast in the same impostor pass. Bond outlines are an "inverted hull"
(inflated cylinders, back faces only), weighted per bond by its character so
outlines fade in and out with forming and breaking bonds. Outline width is given in logical
pixels and multiplied by the pixel density. Sphere silhouettes use
alpha-to-coverage when MSAA is available. The dark theme remains an option.
*Revised (kurzgesagt-style branch):* smooth (Blinn-Phong) shading is removed;
see D18.

### D14 — Editing internal coordinates moves groups
Setting a distance, angle or dihedral moves the moving atom's whole group:
everything attached to it once the mover–pivot bond is cut. Connectivity is
exactly the set of *drawn* bonds (`Renderer.isDrawn`: "Hide weaker" and
"Longest bond"), minus bonds the user cut (X), so what moves together is what
looks connected. "Hide weaker"
defaults to 0.25 so near-invisible contacts don't tie groups together. If the two atoms aren't bonded, the mover's whole molecule
moves, so pulling two fragments apart is one edit. If the group can't be split
off (rings, or non-bonded atoms in the same molecule), only the atom moves.
"Both sides" applies half the change to each side. Dihedrals rotate about the
B–C axis. The logic lives in `core/geometry.zig` and is unit-tested against
known geometries.

Edits are stored per frame and replace the file's frame whenever it's shown.
The frame's energy is dropped, since it no longer describes the geometry. Undo
restores the atoms (and the energy, once no edit is left), and edited frames can be saved as XYZ (Ctrl+S). The same
path can be scripted from the CLI (`--select`, `--set`, `--save`), which is how
it's verified headlessly.

### D15 — XYZ is the clipboard format
Ctrl+C writes the selection (or the whole frame) as XYZ. The comment line
holds `key=value` provenance (`source=`, `frame=`, `atoms=` as 1-based ranges,
`frame_energy=` for partial copies, `edited=T`). The `energy=` key is written
only for whole frames, so it never misdescribes a fragment. Ctrl+V accepts
XYZ, bare `El x y z` lines (optionally with Gaussian freeze flags), or
Gaussian/ORCA inputs. By default it appends them to the current frame as a
fragment (an undoable edit that becomes the selection; moved beside the
structure if it would overlap). Ctrl+Shift+V opens them as a new structure.
Undo therefore snapshots whole frames, since a paste changes the atom count.
ImGui keyboard navigation is off, and app shortcuts yield only while a text
field is being edited (`WantTextInput`), so focusing a panel doesn't swallow them.
On Wayland SDL serves clipboard data lazily, when another app asks for it.
On the user's compositor SDL 3.4 also cancels its own clipboard data right
after taking ownership (calling the cleanup callback) while it keeps serving
paste requests. So the copied text lives in a C-allocated buffer that is only
replaced by the next copy, and the cleanup callback deliberately does nothing.
Freeing on cleanup, or using `SDL_SetClipboardText` (whose internal copy is
freed the same way), pasted allocator garbage into other apps.

### D16 — Lasso on Ctrl+drag; Ctrl+A grows the selection
Left, right and middle drags are taken by the GaussView camera controls, so
the lasso is Ctrl + left drag (Ctrl+Shift removes). It selects by projected
atom centre, so hidden atoms behind others are included. Molecule selection
is Ctrl+A rather than double-click: it grows the selection to the whole
molecules of the selected atoms (via drawn, uncut bonds), and a second press
selects everything.

### D17 — Alt turns camera gestures into fragment gestures
*Buttons changed 2026-11-24.* Holding Alt applies the mouse to atoms instead of
the camera: left drag translates, right drag twists, middle (or Shift + left,
for touchpads) rotates. The moving group (`drag.chooseGroup`): with several
atoms selected, all of them as one rigid body about their centre, if one of
them is grabbed. With exactly one selected (the base), grabbing another atom
moves everything reachable from it *without passing through* the base
(`geometry.beyond`), around the base; grabbing the base itself moves its
molecule, around the base. With nothing selected, the grabbed atom's molecule
moves about its centre. Twisting needs a base and another atom, for the axis.
Only atoms can be grabbed: which end of a bond would move wasn't clear.
A gesture without meaning is refused with a message, and doesn't turn the
camera instead. A drag that worked says nothing, changed or not: it is seen. An earlier rule made the first selected atom the base
of any multi-selection. It was dropped because it left that atom behind when
moving a pasted (fully selected) fragment. Groups that bonds can't separate can
get an explicit pivot later if needed.
Blocking the base atom, instead of cutting the base–grabbed bond as the
coordinate edits do, makes grabbing *any* atom of a branch move the whole
branch. In rings the rest of the ring swings about the base, with distances to
the base preserved. With a base atom, the grabbed atom follows the cursor on
its sphere around the base, keeping to the hemisphere it started on.
Positions are recomputed from the drag-start snapshot every motion, so there
is no drift. The whole drag is one undo entry.

### D18 — Theme and style are independent; flat style
Display has two independent choices. The theme (light/dark) owns the
background, bond palette, accents and UI colours. The style (cel/flat) owns
shading, drop shadows, depth fade and atom size. Element colours are the same
everywhere: familiar hues (red O, blue N, green halogens, yellow S, orange P,
gold Au) with teal carbon, the hue CPK leaves free (in the Jmol/GaussView
scheme only noble gases and the 4d metals use it; here those get muted
colours). Their lightness is
spread so bonded pairs stay distinguishable under simulated colour-vision
deficiencies. The flat style, inspired
by Kurzgesagt's flat illustrations, draws solid-colour atoms with highlight
dots, no outlines, flat drop shadows and a depth fade toward the background. Smooth shading was
dropped: cel and flat cover what it offered. The light background is a
low-chroma blue-grey, and both bond palettes move monotonically away from the
background (see docs/BONDS.md and docs/style-refs/kurzgesagt/README.md).

### D19 — Colour shows the family; labels resolve look-alikes
No palette can give ~100 elements distinguishable colours: people tell apart
roughly a dozen at a glance, fewer with colour-vision deficiencies. Even
GaussView/Jmol's full table only encodes the family, with near-identical
neighbours (Ru/Rh, the lanthanides). So: the familiar elements and a few
catalysis metals (Cu, Ag, Pt, Au) get hand-picked colours; every other
element gets a muted colour for its family, so it can't pass for C, N or O.
Identity is then resolved per structure: if two elements present could be
mistaken for each other (worst-case OKLab distance below 0.07 across normal
vision and simulated protanopia, deuteranopia and tritanopia), the rarer
one's atoms get their element symbol drawn on them. A lone rare element is
not labelled (the inspector's element key names it), and H/C/N/O never
trigger labels against the everyday organic elements (unit-tested), so
labels stay rare and clutter stays low.

### D20 — Vulkan instead of OpenGL
OpenGL is deprecated on macOS and frozen everywhere; the renderer moved to
Vulkan 1.3 with vulkan-zig's generated bindings (D1's OpenGL part is
superseded). Choices that keep it small:
- **Bindings from a pinned registry.** vulkan-zig (its `zig-0.17-compat`
  branch) generates `vk.zig` from `vk.xml` in a pinned Vulkan-Headers
  package, whose C headers also build ImGui's Vulkan backend. Entry points
  come from SDL's loader (`SDL_Vulkan_GetVkGetInstanceProcAddr`), so nothing
  links libvulkan.
- **Vulkan 1.3 core features:** dynamic rendering (no render pass or
  framebuffer objects), synchronization2, and dynamic cull mode / depth
  writes, so one pipeline covers a shader's draw, outline and translucent
  variants that differ only in that state. Blend modes still need their own
  pipelines (none, alpha, multiply for flat shadows).
- **OpenGL conventions kept.** The camera still builds OpenGL projection
  matrices; vertex shaders remap clip z to [0, w], and the scene viewport has
  a negative height so NDC y points up and the winding (CCW front faces, the
  outline hulls' front-face culling) is unchanged. The backdrop cache is drawn
  with a normal viewport, so the blit samples it the same way up.
- **Frames in flight:** two. Uniforms and instance buffers are per frame
  slot; `upload` snapshots the scene and each slot copies it the next time it
  draws, so a frame still on the GPU never sees a half-written buffer. All
  buffers are host-visible (scenes are small next to what the GPU can read
  over the bus). Shared targets (MSAA colour, depth, backdrop cache) need no
  copies: barriers order frames on the one queue.
- **4x MSAA always**, resolved into the swapchain image at the end of the
  scene pass; ImGui draws in a second, single-sampled pass on top.
  Swapchain format is UNORM, as the shaders write sRGB-encoded colours (as
  they did into OpenGL's default framebuffer).
- **Shaders** are GLSL 450 files compiled to SPIR-V by `glslc` at build time
  and embedded. Compiling GLSL in Zig (glslang from source) would avoid the
  external tool but adds a large C++ build; shaderc ships with every Vulkan
  SDK and distribution.
- **ImGui's Vulkan backend** keeps C++ linkage (it overloads a function, which
  cimgui's `extern "C"` mode can't express) and is reached through a small C
  wrapper (`cshim/imgui_vulkan.cpp`) that takes raw handles.
- **Screenshots** copy the swapchain image to a host buffer; `--profile` uses
  timestamp queries, read back when a frame slot comes round again.

### D21 — Lock rotation moves the camera, not the atoms
*Extended by D26: one lock for playback and diffs, which an edit switches off.*
"Lock rotation" keeps a structure's orientation steady across frames. The
frame's coordinates are left alone: picking, measuring, editing and saving
all keep working on the file's coordinates. Instead the camera follows each
frame's rigid motion. When the lock is switched on, the displayed frame
becomes the anchor. Each newly shown frame is superposed onto it (Horn, as
in diffing), and the camera turns by the motion between the frame it was
following and the new one (`Camera.followRigid`). Because every frame is
measured against the same anchor, a frame looks the same however you got to
it (scrubbing, stepping, playback), and the user's own rotations in between
are kept. The backdrop pattern gets the same correction, so the scene as a
whole stays still. A frame with different atoms restarts the lock there.
Interpolated positions are superposed as they are drawn, so the camera turns
evenly between steps too.

### D22 — Glass style: translucent atoms and bonds drawn in layers
A fourth style (experimental, `--glass`), inspired by Apple's "Liquid Glass":
atoms and bonds are tinted glass that refracts what is behind them, filtered
by their colour, with a bright rim on the lit side, a tinted glow opposite
it, a Fresnel sheen and slight dispersion (shaders/glass.glsl). Atoms are
1.2x larger so the refraction shows. Faint (alpha-blended) contacts stay as
they are and refract only the backdrop.
- **Refraction samples a copy of the scene.** A shader can't read the target
  it draws into, so before glass is drawn the MSAA scene is resolved into
  `Gpu.scene_copy` (`snapshotScene`: end the pass, resolve, resume with load
  ops). The backdrop cache is always kept for the same reason, holding the
  plain background when the pattern is off.
- **Layers instead of one snapshot per object.** Glass only needs what is
  behind it that it overlaps on screen. Every atom and bond is a screen-space
  capsule (an atom has zero length); on the CPU, going from far to near, each
  goes one layer above the farthest-placed capsules it overlaps (a grid of
  screen cells finds them; src/render/glass_layers.zig, unit-tested), so
  objects sharing a layer never overlap and one snapshot per layer is exact.
  This reruns only when the view or the scene changes. Bonds sort by their
  midpoint, so they usually fall between their two atoms; split into halves
  they would sort more finely, but the second half refracts the first one's
  open end, leaving a dark notch. The cap is 24 layers (a 77-atom complex
  needs about 22; deeper objects share the last layer and hide what they
  overlap); above 40000 objects there are two layers, bonds then atoms.
  Depth peeling or order-independent transparency would avoid the CPU sort
  but can't refract: they blend, they don't bend what is behind.
- **Cost.** Each snapshot resolves only the screen rectangle its layer
  covers, widened by how far refraction can reach, and while glass pauses the
  pass the resolve into the swapchain image happens once at the end instead
  of at every pause. That took a 22-layer frame from 8 ms to 1 ms at 1080p on
  an Intel Xe iGPU (cel: 0.25 ms). The MSAA colour and depth targets are no
  longer transient (lazily allocated memory on tilers), as glass stores and
  reloads them mid-frame; other styles still discard them after the resolve.

### D23 — Liquid glass: per-atom blobs from a smooth union
Glass's "Liquid" option (on by default; `--no-liquid` turns it off) makes
bonds flow into the atoms like drops of glass. Each atom is drawn as one
ray-marched blob (shaders/liquid.frag): the smooth union of its sphere, its
bonds as capsules and its bonded neighbours' spheres, with colours blended by
the same weights.
- **Seamless blobs.** A blob only draws surface on its side of each bond: a
  plane across the middle of the gap between the two spheres. The neighbour
  draws the rest from the same field, so the union of the blobs is one
  surface with no internal faces. Both sides must compute the same field near
  the plane, so the smooth union is the exponential one (log-sum-exp), which
  doesn't depend on the order primitives are combined in. The common
  polynomial smin does, and two blobs would disagree slightly at the seam.
  Each blob leaves out its neighbours' other bonds; their weight at the plane
  is about e^-6, far below a pixel.
- **Glass layers per blob.** Each blob is one object in the glass layering
  (D22), with its bounding sphere as its disc; there are no separate bond
  objects. Refraction fades out toward the ownership planes: the blob drawn
  second would otherwise refract its neighbour's glass right beside it and
  show a tinted seam.
- **Cost.** Rays are first tested analytically against every primitive,
  inflated by the most the union can swell it (k ln N), so the empty space
  between bonds in a blob's bounding circle costs nothing, and the march
  starts at the surface. That brought a 77-atom complex from 6 ms to 2.8 ms
  per frame at 1080p on an Intel Xe iGPU (non-liquid glass: 1 ms).
  Per-atom links (neighbour, bond radius and colour, plane) live in a storage
  buffer per frame slot (binding 3).
- **Limits.** Faint (alpha-blended) contacts stay as separate rods, so metal
  clusters drawn with weak contacts look like non-liquid glass.


### D24 — One owner for each fact about a frame
*Decided and implemented 2026-11-24.* Terms are in GLOSSARY.md. Data flows
one way: the frame stream owns file frames, the edit session owns the current
atoms of every frame, and the displayed geometry is derived from both and never
edited.
- **Frame stream:** answers ready, pending or failed per frame. Prefetch and the
  energy scan continue past a bad frame; playback skips it. It is named once and
  retried only when the user goes back to it.
  The timeline position stays at the bad frame (the last good one stays on
  screen), so stepping on from it works; playback that ends there returns to the shown
  frame. Holding the button or a key there isn't a retry.
  Saving (`saving.zig`) reads file frames from the source itself, so that a long
  save doesn't displace what the stream has ready. It leaves out frames that can't
  be read, and says how many.
- **Edit session:** an edit is a transaction tied to its frame. A frame change,
  undo, redo, paste, revert, close or open aborts one in progress and restores the
  atoms. Starting an edit pauses playback. Pausing floors: it shows the step played
  from, however near the next one is (until 2026-11-24, the nearer), as will every
  value on the timeline. A frame is edited only while an edit
  is in effect (or its first edit has left the history). Revert is undoable.
  Opening or closing a file resets everything, including drag and playback.
  The session keeps a copy of the file frame of each frame that was ever edited,
  so undo and revert are immediate even if the stream has evicted it.
- **Cuts** end when the user leaves the frame; the selection carries over unless
  the numbering differs. Delete and its undo translate both. The session records
  each atom's origin (its number in the file, or an id of its own if pasted), so
  any two numberings of a frame can be translated. Steps also restore what
  translating can't (D25). Frames have the same numbering if their elements and origins match.
- **Scene:** built again when what it is drawn from differs (`App.sceneKey`), so
  nothing has to say that it changed something.
- **Displayed geometry:** drawing, picking, lasso, labels and measured values
  use what is visible, blends included. Saving and copying use the real frame.
  Bonds always match the atoms.

The modules don't depend on SDL, ImGui or Vulkan. Order: stream, edit session,
displayed geometry.

### D25 — Selection is part of the undo history (provisional)
*Decided and implemented 2026-11-24; still to be
revisited after trying it.* As
in Blender, selecting can take real effort, so selection and cut changes are
undo steps, one per gesture, with redo (Ctrl+Shift+Z, Ctrl+Y). Geometry steps
jump to their frame. Selection steps apply where the user is, and steps that no
longer apply are skipped. At most 100 geometry steps and 1,000 in total, oldest
selection steps going first. One constant (`edit.selection_steps`) switches
selection steps off. A selection step applies only in the numbering it was made
in, and to cuts only until the frame is left. Undoing a delete, paste or
renumbering revert restores the selection, and the cuts if its frame hasn't been
left since. Scripted picks
(`--select`, `--cut`) aren't steps.

### D26 — One rotation lock, for playback and diffs
*Decided and implemented 2026-11-24; extends D21.* Lining frames up is only
ever a change of view. The checkbox stays where it is, above the energy plot.
While diffing, its anchor is the reference. Starting a diff turns it on and
ending the diff restores its previous state; otherwise it is off by default. A
geometry edit unlocks it, which just stops the updates, so nothing jumps;
relocking refits. The current structure is drawn at its own coordinates, so
Alt-drag works in the overlay. The reference has a placement applied only when
drawing. Camera and placement move together, so on screen the reference and the
background stay still. A frame with another numbering leaves both as they are
while diffing, instead of restarting the lock there (D21). The diff panel can show both frames at their
file positions.

### D27 — The timeline's zoom, scroll and scales
*Decided and implemented 2026-11-24.* Ctrl+wheel zooms the plots at the mouse;
Shift, a sideways swipe or a middle drag pans; the wheel alone scrolls through the
plots. (For a while the wheel alone zoomed, as in Blender; with several plots it is
needed for scrolling.) The frame axis and its marks stay in view. Zooming, there and in the 3D view, goes by the hand (up is in) even
if scrolling is set to be natural; panning follows the setting. A strip and
a slider do everything without modifiers. While playing, the playhead runs to
the middle and the plot then moves steadily under it, unless the user panned away.
By hand, the plot moves only as far as needed.
Only atom positions are ever interpolated, to make trajectories easier to watch;
values aren't, and are drawn as steps: each until the next frame. At least ten
frames are in view. A value scale is that of the whole run and changes only when the user
fits it, so a height always means the same value. The window's arithmetic, including
the wheel, is in `data/window.zig`.

### D28 — Attached data
*Decided and implemented 2026-11-24.* Sources are read in the background, under a lock
held briefly (a few lines, or a part of a search), and never changed. A file that fails halfway keeps what
was read, where it was. After a rewind later rows win. Which frame a row belongs to
comes from matching energies (up to 64 spread rows, all the same to the printed digits, at
least 8 different; wrong rows between them aren't seen), else from the clock of a file placed so or confirmed, both time units being
known, else it is guessed from the number of rows. It is proposed with that evidence, and
better evidence replaces it until the user confirms it or sets it by hand, which
confirms it. A rule the user picks keeps up with its evidence. A time unit
comes from the header or from any PLUMED log or input beside the file, and hills are drawn
as points: both are known by their contents, never by names, and files that disagree
count as none. One that isn't found is asked for and never assumed, PLUMED's default included. Where plotted rows
go past the trajectory, the axis goes with them and is hatched; numbers set by hand count up to its own length.
Folders only offer files; the user picks. Data goes with the trajectory it was
attached to, and so does an open dialog's answer. Parsing, alignment and reading
values are in `data/`.

### D29 — The timeline's axis
*Decided and implemented 2026-11-25.* It is the frame, a path's coordinate (D30), or any column of a source that only
goes one way, chosen in a menu at its left end, where the others say why not. Frames
between two rows are spread evenly between their values, so that each has its own place
(they were all at the row's for a day; the user found that worse). Only places are
estimated, and the readout says so; plotted values are never interpolated, only atoms, to
animate them. After a column's last row all are at its place, and before its first they
have none. A time's unit must be known. The playhead may rest between frames, at
a number typed in: what is shown, read out and edited is the frame's, or the
row's, before. Places run from 0 to the last frame's number, so
zooming is the same for every axis (`data/axis.zig`).

### D30 — Reaction paths
*Decided and implemented 2026-11-25.* The frames of a Gaussian IRC go from one end over
the starting point to the other, with the larger drop in energy to the right (the user's
convention), and open at the highest point, which is marked and need not be point 0. The
coordinate is the axis at once. Its unit is shown where the file says. Its values are the
file's, with the signs of its summary (negative on the reverse path), so the axis may run
from + to -. Gaussian prints point 0 as the
input had it and the others on their centre of mass, so point 0 is moved there when read,
which the inspector says (the user; an exception to D26, as only the log's origin
changes). It is done only if all the others are there. Only its points' own coordinates are used, so a
log whose frames don't all have one doesn't offer it.

### D31 — One variable per plot
*Decided 2026-11-25.* A plot has one variable and one y axis. Sharing plots, with a
second axis, was planned and dropped by the user: too complicated for too little gain.
Plots can be resized and collapsed; the panel hangs from the window's bottom, so an
edge is dragged by its top, and it follows the mouse.

### D32 — Stale values
*Decided and implemented 2026-11-25.* A sample is stale if the frame it is at (the last at
or before its position) is edited, and the trajectory's energy of an edited frame is
stale; undoing or reverting the edit makes them current again. They are kept, drawn
dashed with hollow dots (not by colour alone), and read out with "(stale)"; the
inspector shows the file's energy as "E (stale)". Anything combined from a stale value
is stale (`data/stale.zig`). Saving and copying an edited frame write no energy. An
edited frame's mark names the step that last edited it.


### D33 — Finding it again
*Decided and implemented 2026-12-01.* Closing a trajectory remembers, by its absolute path
with size and modification time, what is attached (each by the same), how each is lined
up, units the user chose, the lanes, the axis, the energy plot, the panel height and the
view window (in frames). It is kept in one file, `remembered`, in the app's config
folder, newest first, at most 200 trajectories; it is written whole (to a new file,
then renamed), and what could not be written is kept and written with the next. A
damaged entry is left out; another version of the file is ignored. Screenshots,
profiling and replays neither read nor write it.

Opening the trajectory again brings it back. A file that is gone keeps its place, its
plots and its axis in the Data panel, with Locate... and Forget. One that changed, or
one located in its place, is marked and its position is unconfirmed again. Columns
that no longer exist are named in the bar. Data files beside a trajectory are offered
in the Data panel (never attached by themselves).

*Revised 2026-12-02:* Companion data files beside a trajectory are always rescanned on
every file open, `F5` reload, and when manually opening the Data panel (`+ Data`),
deferring to the current files on disk rather than offering only once, since research
folders change frequently. Already-attached files are excluded so the panel stays
quiet once everything in the folder is attached; scripts can pass `offer_data=False`
to `cv.open()` to suppress auto-opening.

Reload (F5) reads the trajectory and its data again, through the question about
unsaved edits, and keeps the frame. Unlike opening again, what was confirmed stays
confirmed: confirming means nothing found later changes it, and a file that grew is
expected to have changed.

### D34 — The whole test run, at full speed
*Decided and implemented 2026-12-01.* `--profile FRAMES` with `--lane`s measures the
timeline instead of the GPU: whole frames while files and energies are read, then while it
pans, zooms and plays, each for FRAMES frames; then peak memory and how each file was lined
up. `--lane VARIABLE` (repeatable), which came in with the lanes, gives a variable a lane
from the command line, for screenshots and profiles.

Measured in a release build at 1600x1000 (Intel Iris Xe). The test run (metad.traj, 492,963
frames, with md.log, COLVAR and HILLS, 8 lanes): md.log by matching energies, COLVAR and
HILLS by its clock, with no hand edits; 220 fps panning, 474 zooming, 226 playing; the
slowest frame while reading 9 ms; 55 MB at most. 8 lanes of a million samples, with as many
frames: 110, 206 and 155 fps; the slowest frame while reading 34 ms; 131 MB at most. Matching
energies, which runs on the UI thread a slice per frame, takes 200,000 values per frame (about
2 ms), not a million: with a million, panning fell to 74 fps.

+ and - zoom the timeline at the playhead (the spec's "zoom ... by keys"). Choosing
"unknown" as a time unit is the user's choice like any other: a unit found later doesn't
replace it, and it is remembered.

### D35 — The inbox of 2026-12-01: smaller items
*Decided with the user 2026-12-01 (triage and grilling); not yet implemented.*
- **Fit** fits the selection if there is one, else everything, with at least 3 Å around
  it; no new key. The menu says "Fit to selection" while something is selected.
- **The rotation lock** holds still the atoms selected when it is switched on; with none,
  all atoms alike, as before. Fitting every atom equally swung the view by up to 5° a frame
  where the molecule changes shape (mlip/snapshot, frames 7690–9090: RMSD to the anchor up
  to 4.9 Å, the eigenvalue gap of Horn's matrix down to 0.08), though atoms moved 0.08 Å.
  A robust fit was agreed for when nothing is selected, and dropped once measured there:
  with no part staying rigid, it chose a different "rigid part" from frame to frame, and
  turned the view by up to 125° between samples two frames apart (93° starting each from
  the last one's weights), where the even fit turned at most 7.7°. Pulling the fit toward
  the last rotation when it is ambiguous turned it at most 4.0° (6.1° with a weaker pull),
  at the cost of a view that depends on the path to a frame. On the user's run
  (mlip/15930379, the same frames): 8.4° even, 4.7° pulled, 3.7° holding the gold's
  neighbours still (which then turns the view 840° over the stretch, with them). The user
  took the pull: it is the view, never the atoms, so depending on the path is fine. It
  acts only as far as the fit is unclear (`align.superposeNear`: none once the best
  eigenvalue stands out from the next by half of it), so a rigid motion is still followed
  exactly; that way it turns at most 4.9° on the user's run and 4.2° on the snapshot.
- **Ctrl+Shift+N** and File > New window start another chemviewer, empty.
- **The window** remembers its size and whether it was maximized, in the settings; the
  first run is maximized. KWin's xdg-session-management would restore it, but SDL doesn't
  use it and the window would have to be made by hand: again when SDL supports it.
- **Negative FPS** plays backwards; Loop wraps from the first frame to the last.
- **The tooltip** shows a frame's title (an XYZ comment, without the energy), cut at about
  80 characters.
- **PLUMED's energy unit** (from plumed.log or plumed.dat, else kJ/mol, said to be the
  default) is that of `*.bias`, `*.rbias`, `metad.rct` and HILLS's `height`.
- **Files beside a trajectory** open the Data panel, under "Found beside it", instead of
  a line in the bar (replaces that part of D33); once per trajectory, never attached by
  themselves. The Data panel opens in the top-right corner if there is room.
- **Atom numbers** sit on a small rounded label of the theme's panel colour.
- **Shift+drag** on the plots marks a range, a band on every plot; a click or Esc over the
  timeline clears it. "Save range as XYZ..." in the File menu saves it with edits. Min and
  max over it show under each plot's label. Not on the strip yet, whose drags pan and
  zoom. A right click on the band (a right press let go within 2 px; a right drag scrubs
  finely) opens its menu: save, or clear. `--range A,B` marks one from the command line.
- **Frozen bonds**: "Bonds of the reference" in the Diff panel draws the reference frame's
  bonds on every frame, by atom number, in the colours they had there; only their shape
  follows the atoms. Bonds that would form instead aren't drawn, and are counted (of those
  drawn: one too weak to be drawn in the reference counts as formed). Moving and selecting
  go by the bonds drawn, these included, so that what moves together is what looks bonded.

### D36 — Commands, a console, and Python
*Decided with the user 2026-12-01, refined and implemented 2026-12-02.* As in FreeCAD,
every user action is a named **command** with arguments, run through one dispatcher, and
echoed in a **console** (a floating panel like Diff and Data) as a line of Python
(`cv.select([12, 15])`) with its result or error. Gestures are echoed when they end; camera
moves aren't, unless "Verbose" (a checkbox, remembered) is on, which also echoes the steps
inside gestures. Hover is never echoed. Scripts run any command, with the same undo (one
command = one undo step) and the same questions as the user: the app is driven through the
same layer it is scripted through.

To keep the UI completely immune to GIL contention or hung scripts while preventing
behavioral drift, every command is defined once as a typed Zig `Command` schema with one
`execute` implementation. UI actions execute `cmd.execute` directly on the UI thread
without touching Python, and echo `cmd.formatPython` derived from the same comptime struct
metadata. The Python `cv.*` module wrappers are generated from that exact same schema,
parsing Python arguments into a `Command`, submitting it to the UI thread over a `std.Io`
channel (waking SDL immediately), and executing the exact same `cmd.execute`. An exhaustive
round-trip test runs every `Command` variant's echoed string through real CPython and
verifies it decodes back to the identical `Command`.

Python is CPython through its stable ABI (3.9 and newer), loaded dynamically at runtime
(`dlopen` / `LoadLibrary`) so the build stays free of compile-time Python link dependencies:
a user-selected or environment interpreter (`--python`, settings, `venv`, `pixi`, `conda`,
or system `python3`) first, with a bundled standalone interpreter for release installers
later. Python runs on a dedicated script thread so long scripts, streamed frame loads,
saves, and "Not saved yet" prompts never freeze the viewport, with a Stop button to
interrupt a running script. Read-only queries (`positions`, `numbers`, `energy`, `cell`,
`pbc`, `distance`, `angle`, `dihedral`) also accept an optional `frame=` argument so
trajectory analysis loops don't move the playhead or rebuild the scene. Python `stdout` and
`stderr` mirror to the process's `stdout`/`stderr`, and `--script FILE` and `--repl`
(interactive or piped `stdin`/`stdout` on the same worker thread and namespace) support
automated and agent-driven workflows.

The API is plain Python, for old interpreters. Atoms and frames are numbered from 1, as in
the UI; `cv0 = cv.zero_indexed()` returns a 0-based view without mutating global state.
Input recordings (`--record`) stay separate: they reproduce lag, scripts reproduce work.
LuaJIT was faster to embed but few researchers know it.

### D37 — Computed variables and finding frames (embedded Python DSL)
*Decided with the user 2026-12-01, refined 2026-12-02, implemented 2026-12-09.* Rather than
inventing a second expression language, computed variables and frame filters use an
**embedded Python DSL** over the existing CPython runtime (D36), keeping features
orthogonal. Expressions are valid Python evaluated per frame with lightweight helpers
in scope: `d(i, j)` (Å), `a(i, j, k)` (degrees), `t(i, j, k, l)` (degrees), `energy`,
`frame` (1-based; 0-based via `cv.zero_indexed()`), `positions`, `numbers`, `cell`,
`pbc`, `data(source, variable)`, plus the Console namespace. Callables (`lambda f: ...`)
receive a `Frame` object exposing the exact same methods/attributes. Scans run directly
on the Python worker thread against a read-only `Source` + edit snapshot with zero
per-frame UI round-trips: progressive chunked streaming with progress and Stop from the
UI, synchronous completion returning values/match indices from scripts.

All data-source paths across the app (`attach_data`, `add_lane`, `data(source, var)`,
etc.) use strict, unambiguous filesystem semantics: relative paths resolve against the
directory of the opened file, absolute paths resolve directly, with zero fuzzy basename
matching. Geometry helpers use raw Cartesian coordinates matching the measurement bar
and read **edited frames** live (not stale); accessing `energy` or `data(...)` on an
edited frame dynamically marks that frame's sample **stale** (D32), and editing/undoing
a frame re-evaluates it immediately. Per-frame `None`/`NaN`/`Inf` is treated as missing
(gap / `False`); runtime exceptions abort the scan with the exact 1-based frame number
and Python error.

Computed variables live in a **Computed** section of the Data panel (plus a one-click
**Plot** button in the measurement bar for 2–4 selected atoms), share the timeline's
lane stack and monotonic X-axis menu, and string expressions are remembered per
trajectory (D33; Python callables are session-only). **Find frames** lives in a compact
`Ctrl+F` panel (Enter to run, history, Whole vs Marked range scope, `"Save matches..."`
for XYZ/`.traj`), draws coalesced match tick marks on the timeline axis, shows per-lane
`min`/`max` over matches, and steps with `]` / `[` and `F3` / `Shift+F3` (wrapping around,
leaving `N` on Atom numbers). General expression-to-PLUMED translation is dropped in
favour of D38's live PLUMED panel.

### D38 — Trying out PLUMED input
*Decided with the user 2026-12-01; not yet implemented.* A PLUMED panel takes input as in
plumed.dat and shows, for the current frame, every labelled action's value and each bias's
energy; it is re-evaluated as it is typed, with PLUMED's errors at their lines. A graph
shows a bias against one of its arguments, the others on sliders that "Use the current
structure" sets from the frame; one bias, or the total. "Show over the trajectory" runs it
over every frame into lanes. The input is remembered per trajectory, and can be copied or
saved. Forces as arrows later.

PLUMED 2.10.2 is linked in statically: a pinned dependency built by our build.zig (its
generated files written by it), compiled into the program so that its actions' static
registrations are kept. Its default modules without cltools, molfile and xdrfile, with
opes; without asmjit (Lepton interprets CUSTOM), so every platform is the same. A new
PLUMED object per evaluation, through `plumed_cmd_nothrow`. A bias against a CV uses
`PUT` and `setValue` with no atoms. PLUMED is LGPL-3: its texts and notices are shipped,
and the About box names it.

Order of work: the small items of D35, then the labels, ranges and frozen bonds, saving
ASE trajectories, then D36's commands and console, D37, D38, and Python last; each larger
one with a spec reviewed before any code.
