# chemviewer

A fast, GPU-accelerated molecular structure and trajectory viewer for computational chemistry. Built for scrubbing large MD and metadynamics trajectories, inspecting QM optimisations and IRCs, plotting time-series data alongside structures, and making quick geometric edits.

## Supported formats

- **Geometries & trajectories:** XYZ / extended XYZ, ASE `.traj`, Gaussian input (`.gjf`, `.com`) and output (`.log`), ORCA input (`.inp`) and output (`.out`)
- **Companion time-series data:** PLUMED `COLVAR` / hills / logs, whitespace- or comma-delimited tables, and `plumed.log` unit detection
- **Export:** XYZ and ASE `.traj` (single frame, edited frames, marked range, matching frames, or full trajectory)

## Key features

- **Continuous bond character (no binary bond guessing).** Every pair that *could* be bonded is drawn and coloured by a continuous bond order (`0 → single → double → triple`) from per-pair Pyykkö covalent radii ([docs/BONDS.md](docs/BONDS.md)).
- **Colour-blind-safe visuals.** Bond order reads from lightness alone, element colours stay distinct under colour-vision deficiency, and potentially ambiguous element pairs are automatically labelled (View → Element labels). Choose between Cel, Flat, Flat+, Aero, and Glass styles in Light or Dark mode.
- **Fast streaming timeline & companion data.** Large XYZ and ASE `.traj` files stream on demand with background prefetch. Plot energies alongside PLUMED `COLVAR` or tabular data (`+ Data` or drag-and-drop), use any monotonic variable or IRC coordinate as the X axis, and zoom smoothly from the whole trajectory down to single frames. Companion files beside your trajectory are auto-detected and remembered per file.
- **Find & computed variables.** Press `Ctrl+F` to filter frames with Python expressions (`d(1, 2) < 2.2 and E < -100`, `angle(...)`, `dihedral(...)`, `cv1 > 0.5`), step through matches with `[` / `]` or `F3`, and save only matching frames. Plot any selected distance/angle/dihedral in one click or define custom computed lanes (`d(1, 2) - d(2, 3)`) on the timeline or X axis.
- **Structure diff & rotation lock.** Superimpose any reference frame onto the current frame (Horn/Kabsch) with live orange/blue overlay, RMSD, and max per-atom deviation. **Lock rotation** removes global tumbling across trajectory playback (or holds just your selected atoms still with **Lock selected**).
- **Measure & edit structures.** Click 2–4 atoms to measure and edit distances, angles, or dihedrals with automatic branch motion. Drag fragments directly with `Alt` (move, twist, rotate), double-click a bond to cut/restore it for free ring/ligand motion, copy/paste XYZ fragments (`Ctrl+C` / `Ctrl+V`), and undo/redo (`Ctrl+Z` / `Ctrl+Y`) across edits, selections, and cuts.
- **Embedded Python console & scripting.** Press `` ` `` to open a live Python console backed by your system or venv Python 3.9+ (loaded dynamically at runtime). UI actions echo as runnable `cv.*` Python you can copy straight into scripts, and you can drive chemviewer headless or interactively with `--script` or `--repl`.

## Install

Pre-built binaries and installers for Linux, Windows, and macOS are published on the [GitHub Releases](../../releases) page.

- **Arch Linux (AUR-style PKGBUILD):**
  ```sh
  cd packaging/aur && makepkg -Csi
  ```
- **Other Linux (from source):**
  ```sh
  zig build -Doptimize=ReleaseSafe --prefix ~/.local
  ```

## Controls

Press `F1` at any time in the app to view the full shortcut reference.

### Camera
| Input | Action |
|---|---|
| Left drag | Orbit |
| Right drag ← → / ↑ ↓ | Roll / zoom (up = closer) |
| Middle drag, or `Shift+left` / `Shift+right` drag | Pan (locks grabbed point under cursor) |
| Wheel | Zoom |
| Double-click an atom | Centre rotation pivot on it |
| `F` | Fit selection (or whole structure) into the free viewport |

### Selection & editing
| Input | Action |
|---|---|
| Left click | Select / deselect atom (empty space clears selection) |
| `Ctrl+left` drag / `Ctrl+Shift+left` drag | Lasso add / remove atoms |
| `Ctrl+A` | Grow selection to whole molecules; press again for all atoms |
| `Alt+left` / `Alt+right` / `Alt+middle` drag | Move / twist / rotate selected branch or molecule |
| Double-click a bond | Cut / restore bond (within current frame) |
| `Ctrl+C` / `Ctrl+V` / `Ctrl+Shift+V` | Copy XYZ / paste fragment / paste as new structure |
| `Delete` / `Backspace` | Delete selected atoms |
| `Ctrl+Z` / `Ctrl+Shift+Z` (`Ctrl+Y`) | Undo / redo |
| `N` | Toggle atom numbers |
| `Esc` | Stop saving, cancel drag, clear timeline range, or clear selection |

### Timeline & Find
| Input | Action |
|---|---|
| `Space` | Play / pause |
| `←` `→` or `,` `.` / `PgUp` `PgDn` / `Home` `End` | Step frame / jump 5% / first & last frame |
| Right drag on timeline | Fine scrub (1 frame per pixel) |
| `Ctrl+wheel` / `+` `-` / `Z` | Zoom timeline / reset zoom |
| `Shift+wheel` or middle drag on timeline | Pan zoomed timeline |
| `Shift+drag` on timeline | Mark frame range (shows min/max stats; File → Save range) |
| Drag top edge of a plot or timeline | Resize (double-click to reset) |
| `Ctrl+F` | Open Find filter |
| `]` / `[` or `F3` / `Shift+F3` | Next / previous matching frame |

### Files & windows
| Input | Action |
|---|---|
| `Ctrl+O` / `Ctrl+S` | Open file (or drag-and-drop) / save current frame |
| `Ctrl+Shift+N` | New window |
| `F5` | Reload file and companion data (keeps plots, alignments, and axis) |
| `` ` `` | Toggle Console (Python) |
| `F12` | Toggle frame rate & timing overlay |

## CLI, screenshots & scripting

Render publication figures or automate edits directly from the terminal (works headless with `SDL_VIDEO_DRIVER=offscreen`):

```sh
# High-res headless screenshot of frame 120 compared against frame 1
SDL_VIDEO_DRIVER=offscreen chemviewer traj.traj \
    --frame 120 --diff-ref 1 --screenshot out.png --size 1400x900

# Clean figure with no UI, dark mode, flat shading, custom camera
chemviewer mol.xyz --no-ui --dark --flat --backdrop none \
    --orbit 40,-20 --zoom 2 --screenshot figure.png

# Scripted geometry edits (1-based atom indices, Å / degrees)
chemviewer mol.xyz --select 1,2 --set 1.8 --save stretched.xyz
chemviewer ring.xyz --add ligand.xyz --cut 4,5 --select 1,2 --set 2.0 --save out.xyz

# Open with companion data lanes and a custom X axis
chemviewer metad.traj --data COLVAR --lane cv1 --lane bias --axis time

# Run a Python script or interactive/piped REPL (1-based by default; cv.zero_indexed() for 0-based)
chemviewer traj.traj --script analyze.py
chemviewer traj.traj --python /path/to/python3 --repl
```

Run `chemviewer --help` for the full list of CLI flags (styles, playback, camera poses, `--record`/`--replay` timing diagnostics, and GPU profiling).

## Building from source

Requires **Zig 0.17**, a **Vulkan 1.3** driver, and `glslc` (`shaderc` on Arch/Homebrew, `glslc` on Debian/Ubuntu, or the LunarG Vulkan SDK). On Linux/macOS, SDL3 is found via pkg-config (`sdl3` / `brew install sdl3 pkgconf`; macOS also needs `molten-vk`); on Windows, SDL3 builds from source automatically. Dear ImGui, cimgui, and vulkan-zig bindings are fetched automatically.

```sh
zig build run -- path/to/file.log         # build and open a file
zig build -Doptimize=ReleaseFast          # optimised binary → zig-out/bin/chemviewer
zig build test                            # headless unit test suite
zig build inspect -- file1.xyz file2.traj # headless file summary tool
```

Cross-compiling (e.g. `zig build -Dtarget=x86_64-windows-gnu`) and building SDL3 from source (`-Dsystem-sdl=false`) are supported out of the box. See [docs/PLAN.md](docs/PLAN.md) for architecture details and [docs/DECISIONS.md](docs/DECISIONS.md) for design notes.

## Credits & license

The flat shading style (`--flat`) is inspired by the flat illustration aesthetic of [Kurzgesagt – In a Nutshell](https://kurzgesagt.org) (general look only; no external artwork). See [docs/style-refs/kurzgesagt/README.md](docs/style-refs/kurzgesagt/README.md).

MIT License — see [LICENSE](LICENSE). Bundled third-party notices: [packaging/THIRD-PARTY-NOTICES.txt](packaging/THIRD-PARTY-NOTICES.txt).
