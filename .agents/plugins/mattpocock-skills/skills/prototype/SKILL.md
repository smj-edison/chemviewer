---
name: prototype
description: Build a throwaway prototype to answer a design question (shareable single-file HTML logic demo or multi-variant UI prototype). Use when sanity-checking a state model or comparing UI layouts.
---

# Prototype

A prototype is **throwaway code that answers a question**. The question decides the shape.

## Pick a branch

- **"Does this logic / state model feel right?"** → [LOGIC.md](./LOGIC.md). Build a single shareable HTML file (free-play buttons plus tabbed guided walkthroughs) that pushes the state machine through edge cases.
- **"What should this look like?"** → [UI.md](./UI.md). Generate several structurally different UI variations switchable from one surface.

## Rules that apply to both

1. **Throwaway from day one, and clearly marked as such.** Name it so it cannot be mistaken for production code.
2. **Trivial to run.** One command or double-clicking a single HTML file.
3. **No persistence by default.** State lives in memory.
4. **Skip the polish.** No tests, minimal error handling, no abstractions. Learn fast.
5. **Surface the state.** After every action or variant switch, show the full relevant state.
6. **Capture it when done.** Fold any validated decision into the real code, commit the throwaway prototype to a throwaway branch out of `main` if worth preserving as a primary source, and record the verdict on the ticket.
