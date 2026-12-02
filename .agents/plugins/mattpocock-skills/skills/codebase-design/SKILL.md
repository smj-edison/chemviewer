---
name: codebase-design
description: Shared vocabulary for designing deep modules (module, interface, depth, seam, adapter, leverage, locality). Use when designing or improving a module interface, finding deepening opportunities, deciding seam placement, or improving testability.
---

# Codebase Design

Design **deep modules**: a lot of behaviour behind a small interface, placed at a clean seam, testable through that interface. Use this language and these principles wherever code is being designed or restructured. The aim is leverage for callers, locality for maintainers, and testability for everyone.

## Glossary

Use these terms exactly: don't substitute "component," "service," "API," or "boundary."

**Module**: anything with an interface and an implementation. Deliberately scale-agnostic: a function, struct, file, package, or tier-spanning slice. _Avoid_: unit, component, service.

**Interface**: everything a caller must know to use the module correctly: the type signature, invariants, ordering constraints, error modes, required configuration, and performance characteristics. _Avoid_: API, signature.

**Implementation**: what's inside a module, its body of code. Reach for "adapter" when the seam is the topic; "implementation" otherwise.

**Depth**: leverage at the interface. The amount of behaviour a caller (or test) can exercise per unit of interface they have to learn. **Deep** = large behaviour behind a small interface; **shallow** = interface nearly as complex as the implementation.

**Seam** _(Michael Feathers)_: a place where you can alter behaviour without editing in that place; the *location* at which a module's interface lives. _Avoid_: boundary.

**Adapter**: a concrete thing that satisfies an interface at a seam. Describes *role*, not substance.

**Leverage**: what callers get from depth. More capability per unit of interface they learn.

**Locality**: what maintainers get from depth. Change, bugs, knowledge, and verification concentrate in one place rather than spreading across callers.

## Principles

- **Depth is a property of the interface, not the implementation.** A deep module can have internal seams (private to its implementation) as well as the external seam at its interface.
- **The deletion test.** Imagine deleting the module. If complexity vanishes, it was a pass-through. If complexity reappears across N callers, it was earning its keep.
- **The interface is the test surface.** Callers and tests cross the same seam.
- **One adapter means a hypothetical seam. Two adapters means a real one.** Don't introduce a seam unless something actually varies across it.

## Designing for testability

1. **Accept dependencies, don't create them.**
2. **Return results, don't produce side effects** where pure computation fits.
3. **Small surface area.** Fewer entry points and simpler parameters mean fewer, stronger tests.

## Going deeper

- **Deepening a cluster given its dependencies**: see [DEEPENING.md](./DEEPENING.md)
- **Exploring alternative interfaces**: see [DESIGN-IT-TWICE.md](./DESIGN-IT-TWICE.md)
