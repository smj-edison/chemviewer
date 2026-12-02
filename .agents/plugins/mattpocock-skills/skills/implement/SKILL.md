---
name: implement
description: Implement work described by a spec or set of tickets using TDD at pre-agreed seams, then run code review before committing and closing tickets. Use when the user asks to implement a ticket or spec.
---

Implement the work described by the user in the spec or tickets.

Read `docs/agents/issue-tracker.md` for how to fetch and close tickets in this repo. If the user passes a ticket reference, fetch it from the issue tracker and state its title before starting. If the reference is ambiguous, ask.

Read [tdd](../tdd/SKILL.md) and follow it where possible, at pre-agreed seams.

Run builds and targeted tests regularly (`zig build test --error-style minimal`), and the full test suite and verification checks once at the end.

Once done, read [code-review](../code-review/SKILL.md) and run it on your changes before committing.

Commit your work to the current branch (staging files by name) and close the ticket per `docs/agents/issue-tracker.md`.
