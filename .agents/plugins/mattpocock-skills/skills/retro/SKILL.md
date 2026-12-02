---
name: retro
description: Conduct a retrospective on a coding session and suggest highest-severity improvements to the agent's environment (navigation, automated checks, coding standards, steering files, tooling). Use when the user asks for a session retro.
---

The user has asked for a **retrospective**. You are suggesting improvements to the coding agent's **environment** to improve future runs.

## Steps

1. Read [writing-for-agents](../writing-for-agents/SKILL.md) for the writing style guide.

2. Read the primary sources for the session the user specifies (for Antigravity sessions, check `<appDataDir>/brain/<conversation-id>/.system_generated/logs/transcript.jsonl`). If the user doesn't specify a session, default to the current one.

3. Look for candidates for improvement in these categories:

- **Navigation**: how easy was it to find the right files? Are there hidden dependencies where a **navigation pointer** would help?
- **Automated checks**: are there automated checks that could catch mistakes the agent made? Check `.githooks/pre-commit`, `build.zig`, and `.github/workflows/` first so existing checks aren't reinvented.
- **Coding standards**: should the review agent get a new rule in `CODING_STANDARDS.md`, or should a mechanical violation become a deterministic check instead? Default to building an automated check for mechanical patterns; reserve `CODING_STANDARDS.md` for genuine **judgement calls**.
- **AGENTS.md**: are there steering instructions that belong in `CODING_STANDARDS.md`, a skill, or an automated check instead? Keep `AGENTS.md` lean.
- **Tool economy**: did the agent make expensive or redundant tool calls that could be streamlined?
- **No-ops**: instructions in steering files that don't actually change agent behavior.
- **Information access**: crucial information the agent lacked (logs, headless renders, profiling, replay traces).

4. Present these candidates to the user, ordered from most severe to least severe.

## Reference

### Implementation vs Review

All work goes through two stages: implementation (high context pressure) and review (low context pressure, operates on the diff). Put judgement-call coding standards in `CODING_STANDARDS.md` for the review agent rather than bloating `AGENTS.md`.

### Files

- `AGENTS.md`: always loaded; use sparingly for **navigation pointers** and hard working rules.
- `CODING_STANDARDS.md`: read during review, not implementation.
- Docs (`docs/`): reference files reached by pointers.
- Skills (`.agents/skills/`, `.agents/plugins/`): progressively disclosed procedures and domain reference. Follow [writing-for-agents](../writing-for-agents/SKILL.md).
