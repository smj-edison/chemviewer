---
name: chemviewer-viz
description: Visual, colour, contrast, scaling, and mouse-control conventions for chemviewer. Use when changing rendering styles, colour palettes, bond gradients, themes, UI contrast/scaling, or viewport mouse bindings.
---

# chemviewer Visual & Interaction Conventions

## Colour & palettes

- **Perceptual space**: build colour scales (bond ramps, deviation heat maps, element palettes) in OKLab/OKLCh.
- **Monotonic lightness**: perceived intensity and lightness must change monotonically with bond order / magnitude from the background so order reads cleanly in greyscale and under colour vision deficiency (on light backgrounds, darker = stronger; on dark backgrounds, brighter = stronger).
- **Soft-staircase snapping**: gradients should gently snap toward whole bond orders (`color.snap`) rather than being purely linear.
- **Low-chroma backgrounds**: keep viewport backgrounds near-neutral so saturation belongs to the molecule.
- **Style vs scenery**: visual styles (e.g., Flat / Kurzgesagt) refer to shading and palette treatment, not decorative scenery.

## Theme, shading & scaling

- **Default look**: light mode with cel shading (flat bands + crisp outlines) and clear contrast between atoms, bonds, and background (see `docs/DECISIONS.md` D13, D18).
- **Text contrast**: keep UI text at ≥ 4.5:1 contrast across all themes.
- **Fractional Wayland scaling (1.5x)**: scale ImGui style and fonts by **content scale only**, never the full display scale (`docs/DECISIONS.md` D11).

## Mouse controls (GaussView convention)

Keep new viewport interactions compatible with existing GaussView bindings:
- Left drag = rotate
- Right drag = roll (horizontal) + zoom (vertical; up = closer)
- Middle drag (and Shift + left/right drag) = translate
