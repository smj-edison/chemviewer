---
name: implement-spec
description: Implement an entire spec and its ticket task graph on one integration branch using parallel subagents across the ready frontier, then close out with code review. Use when executing a full multi-ticket spec.
---

You have been provided a spec. This spec should have tickets associated with it under `.scratch/<feature-slug>/issues/` (see `docs/agents/issue-tracker.md`).

The goal is the entire spec implemented on a single **integration branch**, with every ticket resolved the way `docs/agents/issue-tracker.md` closes work.

The tickets are not a list of steps. They are a **task graph** with blocking relationships between them. This means there is always a **frontier** of tickets which are ready to be grabbed.

Communication to and from subagents should be sparse. Communicate primarily through **context pointers**: to the spec, tickets, research notes, and previous commits. Don't duplicate information already available via pointers.

**Implementer subagents** should be launched in parallel with `invoke_subagent` (`TypeName: "self"`, `Workspace: "share"`) so each gets its own isolated working copy sharing the repository's `.git` directory.

## Steps

1. Read the spec and tickets to understand the task graph.

2. (optional) Use a `research` or `self` subagent via `invoke_subagent` to conduct any exploration required by the tickets — relevant codebase files or external documentation. Save exploration notes in a scratch file (e.g. `<appDataDir>/brain/<conversation-id>/scratch/`) accessible by all future subagents.

3. Create the integration branch from the base branch.

4. Launch **implementer subagents** (`invoke_subagent` with `TypeName: "self"`, `Workspace: "share"`) for each unblocked ticket on the frontier. Each implementer subagent:
   - confirms its branch is based on the integration branch before starting, and resets onto it if not;
   - reads [tdd](../tdd/SKILL.md) and builds the ticket test-first at the agreed seams;
   - merges the integration branch tip into its own branch and verifies `zig build test --error-style minimal` before reporting done.

5. Once an **implementer subagent** completes, merge its branch into the integration branch (directly or via a dedicated merger subagent).

6. If this advances the **frontier** of unblocked tickets, launch more **implementer subagents** for the newly unblocked tickets.

7. Once all tickets are complete, read [code-review](../code-review/SKILL.md) and run it on the integration branch. Fix all issues raised by the code review in a single **implementer subagent**.

8. Resolve and commit each ticket per `docs/agents/issue-tracker.md`, and report the integration branch.

9. Clean up finished subagents and their shared workspaces via `manage_subagents`.
