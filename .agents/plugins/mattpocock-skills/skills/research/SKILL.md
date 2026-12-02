---
name: research
description: Investigate a question against high-trust primary sources and capture findings as a cited Markdown file in the repo. Use when researching external docs, specs, or APIs in a background subagent.
---

Launch a background subagent via `invoke_subagent` (`TypeName: "self"` so it can write the findings file, or `TypeName: "research"` if only returning findings to the parent to save).

Its job:

1. Investigate the question against **primary sources** (official docs, source code, specs, first-party APIs), not secondary write-ups. Follow every claim back to the source that owns it.
2. Write the findings to a single Markdown file, citing each claim's source.
3. Save it where the repo already keeps such notes (e.g., under `.scratch/<feature-slug>/`); if no convention exists, put it somewhere sensible and say where.
