---
name: writing-for-agents
description: Reference for writing documents consumed by coding agents (skills, AGENTS.md, and docs reached by pointers). Use when creating or editing skills or AGENTS.md.
---

Reference for writing any document an agent consumes: a skill, `AGENTS.md`, or a doc reached by a pointer. See [SKILL-MECHANICS.md](./SKILL-MECHANICS.md) for skill packaging and frontmatter details.

## Context pointers

A **context pointer** is a reference held in the agent's context (e.g., a skill `description` or a line in `AGENTS.md`) that names out-of-context material and encodes when to reach for it:

- **Front-load the leading word**: put the trigger concept first.
- **One trigger per branch**: collapse synonyms; list distinct cases.
- **Cut identity the body already carries.**

## Context load vs cognitive load

- **Context load** is the per-turn cost of always-loaded text (`AGENTS.md`, skill descriptions).
- **Cognitive load** is the human's cost of remembering what exists.
- Material behind a pointer avoids context load at the cost of one pointer line.

## Information hierarchy & progressive disclosure

1. **In-file step**: ordered actions the agent performs.
2. **In-file reference**: definitions/rules consulted on demand.
3. **Disclosed reference**: separate sibling or linked file loaded only when a branch fires.

Keep each concept co-located under one heading. Disclose branch-specific reference into sibling files to prevent sprawl.

## Steps and completion criteria

End steps on **checkable, exhaustive completion criteria** so later steps don't tempt premature completion.

## Leading words & positive framing

- Prefer compact, familiar **leading words** (_tight_, _red_, _seam_, _tracer bullet_) over repeated sentences.
- Prompt the **positive** target behaviour rather than negation ("don't X"), reserving prohibitions for hard guardrails paired with the positive target.

## Pruning

- **Single source of truth**: avoid duplicating rules across files.
- **Don't cache cheap environment lookups**: cache unwritten conventions, reasons behind choices, and non-obvious gotchas — not things one command or file read reveals.
- **Cut sediment and no-ops**: delete lines that no longer bear on the task or merely restate default agent behaviour.
