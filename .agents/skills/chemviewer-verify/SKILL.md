---
name: chemviewer-verify
description: Headless verification, rendering screenshots, tooltip replay testing, fractional-scale UI checks, and CPU/GPU profiling for chemviewer. Use when verifying rendering, UI changes, tooltips, parsing, or performance.
---

# Verifying chemviewer

## 1. Unit tests & headless parsing

- Run core tests: `zig build test --error-style minimal`
- Inspect parsed files headlessly: `zig-out/bin/chemviewer-inspect FILE...`
- Small committed fixtures live in `src/testdata/` (`ethanol.traj`, `cu.traj`).

## 2. Headless Vulkan screenshots

Render without a display using SDL's offscreen driver and `VK_EXT_headless_surface`:

```sh
SDL_VIDEO_DRIVER=offscreen zig-out/bin/chemviewer src/testdata/ethanol.traj \
  --screenshot renders/<topic>/out.png [--frame N] [--diff-ref N] [--size 1400x900]
```

- **Check Vulkan validation**: debug builds enable the Khronos validation layer. Inspect stderr for `error(vulkan)` lines after every screenshot run.
- **Inspect the PNG** directly using `read_file` on `renders/<topic>/out.png`.
- **Save user-facing renders under `renders/<topic>/`** (git-ignored), not `/tmp`.
- **Non-scripted runs**: wrap with `timeout -k 5 N` because SDL can turn `SIGTERM` into a quit event that the app may not act on.

## 3. Tooltips & hover interactions (`--replay`)

Plain `--screenshot` runs never move the mouse, so hover paths and tooltips never execute. Test every tooltip or hover change with a small replay script:

```text
chemviewer recording 1
window 1400 900
200000 motion 600 795
```

(Timestamps are in microseconds.) Run it headlessly and inspect the PNG + stderr:

```sh
SDL_VIDEO_DRIVER=offscreen zig-out/bin/chemviewer FILE \
  --replay /tmp/hover.rec --screenshot renders/<topic>/tooltip.png
```

## 4. Fractional display scale (1.5x Wayland)

Offscreen runs default to display scale `1.0`, whereas 1.5x displays can trigger different ImGui drawing paths (such as modal dimmed-background assertions). For new ImGui windows or modals, also test temporarily forcing `ImGui::GetIO().DisplayFramebufferScale` to `1.5` in `cvImGuiVulkanNewFrame` (after SDL new-frame), then revert before committing.

## 5. Wayland clipboard caveat

The offscreen SDL driver copies clipboard data eagerly, while Wayland serves it lazily. Headless clipboard round-trips cannot catch lifetime bugs; ask the user to verify with `wl-paste --list-types` or `wl-paste | od -c` when changing clipboard code.

## 6. Profiling

- **GPU timing**: use a release build (`-Doptimize=ReleaseFast`) with `--profile N` (or `--profile-static`).
- **CPU profiling**: `perf record -o FILE ...` and `perf report --stdio`. If `perf_event_paranoid` refuses call graphs (`perf record -g` fails to open events), run plain `perf record` without `-g`.
