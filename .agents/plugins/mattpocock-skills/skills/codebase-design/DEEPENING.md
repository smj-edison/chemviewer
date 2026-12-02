# Deepening

How to deepen a cluster of shallow modules safely, given its dependencies. Assumes the vocabulary in [SKILL.md](./SKILL.md): **module**, **interface**, **seam**, **adapter**.

## Dependency categories

1. **In-process**: pure computation, in-memory state, no I/O. Always deepenable: merge the modules and test through the new interface directly. No adapter needed.
2. **Local-substitutable**: dependencies with local test stand-ins (e.g. in-memory buffers/readers). Deepenable with the stand-in; seam is internal.
3. **Remote but owned (Ports & Adapters)**: services across a boundary. Define a port at the seam; inject transport as an adapter (production + in-memory test adapter).
4. **True external (Mock)**: third-party systems you don't control. Inject as a port; mock adapter in tests.

## Seam discipline

- **One adapter means a hypothetical seam. Two adapters means a real one.**
- **Internal seams vs external seams.** Don't expose internal seams through the external interface just because tests use them.

## Testing strategy: replace, don't layer

- Delete old unit tests on shallow modules once tests at the deepened module's interface exist.
- Write new tests at the deepened module's interface; assert on observable outcomes, not internal state.
