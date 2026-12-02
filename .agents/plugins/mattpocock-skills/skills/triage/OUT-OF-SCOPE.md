# Out-of-Scope Knowledge Base

The `.out-of-scope/` directory in a repo stores persistent records of rejected feature requests. It serves two purposes:

1. **Institutional memory**: why a feature was rejected, so the reasoning isn't lost when the issue is closed
2. **Deduplication**: when a new issue comes in that matches a prior rejection, the skill can surface the previous decision instead of re-litigating it

## Directory structure

One file per **concept** in kebab-case (e.g., `.out-of-scope/dark-mode.md`), not per issue. Multiple issues requesting the same thing are grouped under one file.

## File format

Write in a readable style (short design doc): `# Concept Name`, what is out of scope, `## Why this is out of scope` (substantive, durable reasoning referencing project scope, technical constraints, or strategic decisions), and `## Prior requests` listing closed issues.

## When to check `.out-of-scope/`

During triage (Step 1: Gather context), read all files in `.out-of-scope/` if the directory exists. Match by concept similarity, not keyword. If there is a match, surface it to the maintainer to confirm, reconsider, or disagree.

## When to write to `.out-of-scope/`

Only when an **enhancement** (not a bug) is *rejected* as `wontfix`. Do **not** write here when something is closed as `wontfix` because it is **already implemented**.

1. Check if a matching `.out-of-scope/` file already exists
2. If yes: append the new issue to "Prior requests"; if no: create a new file
3. Post a comment explaining the decision and linking the `.out-of-scope/` file
4. Close the issue with `wontfix`
