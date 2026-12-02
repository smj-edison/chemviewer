---
name: improve-codebase-architecture
description: Scan a codebase for module deepening opportunities, present them as a visual HTML report, then grill through whichever candidate the user picks. Use when asked to review or improve codebase architecture.
---

# Improve Codebase Architecture

Surface architectural friction and propose **deepening opportunities**: refactors that turn shallow modules into deep ones. The aim is testability and AI-navigability.

Before scanning:
- Read [codebase-design](../codebase-design/SKILL.md) for the architecture vocabulary (**module**, **interface**, **depth**, **seam**, **adapter**, **leverage**, **locality**) and principles (the deletion test, "the interface is the test surface", "one adapter = hypothetical seam, two = real"). Use these terms exactly.
- Read `GLOSSARY.md` and `docs/DECISIONS.md` (per `docs/agents/domain.md`) so seams match the project's language and respect settled decisions.

## Process

### 1. Explore

**Scope before you scan: YAGNI.** Deepening pays off where the codebase changes.
- If the user named a direction (a module, subsystem, or pain point), start there.
- Otherwise, check recent `git log --oneline` to find hot spots and let those paths pull your attention first.

Spawn a `research` subagent via `invoke_subagent` to walk the codebase organically and note friction:
- Where does understanding one concept require bouncing between many small modules?
- Where are modules **shallow**, with an interface nearly as complex as the implementation?
- Where have pure functions been extracted just for testability, but real bugs hide in how they're called (no **locality**)?
- Where do tightly-coupled modules leak across their seams?
- Which parts of the codebase are untested, or hard to test through their current interface?

Apply the **deletion test** to anything suspected of being shallow.

### 2. Present candidates as an HTML report

Write a self-contained HTML file to the OS temp directory (`<tmpdir>/architecture-review-<timestamp>.html`) so nothing lands in the repo. Tell the user the absolute path (and open it if appropriate).

See [HTML-REPORT.md](./HTML-REPORT.md) for the HTML scaffold, diagram patterns (Tailwind + Mermaid + custom SVG/CSS), and style guidance.

For each candidate, render a card with: **Files**, **Problem**, **Solution**, **Benefits** (locality, leverage, testability), **Before / After diagram**, **Recommendation strength** (`Strong`, `Worth exploring`, `Speculative`), and any **Decision conflict** callout (citing `docs/DECISIONS.md` `D<N>` when real friction warrants revisiting a settled decision). End with a **Top recommendation** section.

Do NOT propose interfaces yet. After writing the report, ask: "Which of these would you like to explore?"

### 3. Grilling loop

Once the user picks a candidate, read [grilling](../grilling/SKILL.md) and [domain-modeling](../domain-modeling/SKILL.md) and walk the decision tree with them: constraints, dependencies, shape of the deepened module, seam placement, and which tests survive.

- Naming a new domain concept? Update `GLOSSARY.md` inline.
- User rejects a candidate for a load-bearing reason? Offer to record it in `docs/DECISIONS.md`.
- Want to compare alternative interfaces? Follow [DESIGN-IT-TWICE.md](../codebase-design/DESIGN-IT-TWICE.md).
