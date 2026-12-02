# Design It Twice

When exploring alternative interfaces for a chosen deepening candidate, use parallel subagents via `invoke_subagent`. Based on "Design It Twice" (Ousterhout): your first idea is unlikely to be the best.

Uses the vocabulary in [SKILL.md](./SKILL.md): **module**, **interface**, **seam**, **adapter**, **leverage**.

## Process

### 1. Frame the problem space

Write a user-facing explanation of the problem space:
- Constraints any new interface must satisfy
- Dependencies and their categories ([DEEPENING.md](./DEEPENING.md))
- A rough illustrative sketch to ground constraints (not a proposal)

Show this to the user, then immediately proceed to Step 2.

### 2. Spawn subagents in parallel

Launch 3+ `research` subagents in parallel via `invoke_subagent`. Each must produce a **radically different** interface for the deepened module, given a separate technical brief and a distinct constraint:

- Agent 1: "Minimize the interface: aim for 1–3 entry points max. Maximise leverage per entry point."
- Agent 2: "Maximise flexibility: support many use cases and extension."
- Agent 3: "Optimise for the most common caller: make the default case trivial."
- Agent 4 (if applicable): "Design around ports & adapters for cross-seam dependencies."

Include both [SKILL.md](./SKILL.md) vocabulary and `GLOSSARY.md` vocabulary in each brief.

Each subagent outputs:
1. Interface (types, methods, params, invariants, ordering, error modes)
2. Usage example showing how callers use it
3. What the implementation hides behind the seam
4. Dependency strategy and adapters
5. Trade-offs: where leverage is high and where it's thin

### 3. Present and compare

Present designs sequentially, compare them in prose on **depth**, **locality**, and **seam placement**, and give a clear, opinionated recommendation (or hybrid).
