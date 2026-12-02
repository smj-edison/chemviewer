---
name: wayfinder
description: Plan a large, ambiguous effort across multiple agent sessions as a shared map of decision tickets (.scratch/<effort>/map.md and issues/), resolving one decision at a time until the route is clear. Use when an effort is too big or foggy for one session.
---

A loose idea has arrived, too big for one agent session, and wrapped in fog: the way from here to the **destination** isn't visible yet. Wayfinding charts the way as a **shared map** on the repo's issue tracker, then works its **decision tickets** (questions whose resolution is a decision, not implementation slices) one at a time until the route is clear.

Read `docs/agents/issue-tracker.md` ("Wayfinding operations") for how this repo stores the map (`.scratch/<effort>/map.md`), child tickets (`.scratch/<effort>/issues/NN-<slug>.md`), `Type:`/`Status:`/`Blocked by:` lines, and frontier queries.

## Plan, don't do

Wayfinder is **planning** by default: each ticket resolves a decision, and the map is done when the way is clear. Produce decisions, not deliverables, unless the map's `## Notes` explicitly carries execution into the map.

## Refer by name

In narration and the map's `Decisions so far`, refer to every map and ticket by its title (wrapping its link), never by bare numbers or slugs.

## The Map

The map is an **index**, not a store. It lists decisions made with a one-line gist and link to the ticket holding the detail. Open tickets are found by scanning `.scratch/<effort>/issues/`, not duplicated in the map body.

```markdown
## Destination

<what reaching the end of this map looks like. One or two lines.>

## Notes

<domain; skills every session should consult; standing preferences for this effort>

## Decisions so far

- [<closed ticket title>](link): <one-line gist of the answer>

## Not yet specified

<!-- in-scope fog you can't ticket yet; graduates as the frontier advances -->

## Out of scope

<!-- work ruled beyond the destination; closed, never graduates -->
```

## Ticket Types

Every ticket is either **HITL** (worked live with the human) or **AFK** (driven by the agent alone). Never answer a HITL ticket on the human's behalf.

- **Research** (AFK): Surface a fact a decision waits on using primary sources. Launch a subagent (`invoke_subagent` with `TypeName: "self"`, `Workspace: "share"`) that reads [research](../research/SKILL.md).
- **Prototype** (HITL): Build a cheap, concrete artifact to react to by reading [prototype](../prototype/SKILL.md). Link the prototype as an asset.
- **Grilling** (HITL): Default case. Read [grilling](../grilling/SKILL.md) and [domain-modeling](../domain-modeling/SKILL.md) and follow both.
- **Task** (HITL or AFK): Manual or prerequisite work needed to unblock a decision.

## Fog of war & Out of scope

- **Ticket when** the question is already sharp, even if blocked.
- **Not yet specified when** you can't yet phrase it sharply. Graduate patches into tickets as answers clear the fog.
- **Out of scope** records work ruled beyond the destination: close any mis-scoped ticket and add one line with gist + why under `## Out of scope` (not `Decisions so far`).

## Invocation

Never resolve more than one ticket per session (except parallel AFK research tickets).

### Chart the map

1. **Name the destination.** Read [grilling](../grilling/SKILL.md) and [domain-modeling](../domain-modeling/SKILL.md) to pin down the destination.
2. **Map the frontier.** Grill breadth-first to surface open decisions and first steps. If there is no fog (fits one session), stop and ask how the user wants to proceed instead of creating a map.
3. **Create the map** at `.scratch/<effort>/map.md`.
4. **Create specifiable tickets** under `.scratch/<effort>/issues/NN-<slug>.md` with `Type:`, `Status:`, and `Blocked by:` lines.
5. **Fire research subagents** in parallel for any `research` tickets created.
6. Stop: charting is one session's work.

### Work through the map

1. Load `.scratch/<effort>/map.md`.
2. Pick the named ticket, or the first unblocked, unclaimed frontier ticket in `.scratch/<effort>/issues/`. **Claim it** (`Status: claimed`) and save before starting work.
3. Resolve it per its `Type:` line, reading any skills named in `## Notes` (defaulting to `grilling` + `domain-modeling`).
4. Close the ticket with its `## Answer` and `Status: resolved`, and append a one-line context pointer to `## Decisions so far` in `map.md`.
5. Graduate any newly specifiable fog into new tickets, or rule newly exposed out-of-scope work out of scope.
