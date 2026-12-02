---
name: diagnosing-bugs
description: Disciplined diagnosis loop for hard bugs and performance regressions: tight red-capable feedback loop, minimise, rank falsifiable hypotheses, instrument, fix with regression test, and clean up. Use when debugging something broken, crashing, failing, or slow.
---

# Diagnosing Bugs

A discipline for hard bugs. Skip phases only when explicitly justified.

When exploring the codebase, read `GLOSSARY.md` (if it exists) to get a clear mental model of the relevant modules, and check `docs/DECISIONS.md` in the area you're touching.

## Redact

This skill has you show commands, outputs and captured artifacts. **Redact every secret first**: write `<REDACTED>` in its place. Build loops against env vars, so the credential stays in the environment rather than in what you show.

## Phase 1: Build a feedback loop

**This is the skill.** Everything else is mechanical. If you have a **tight** pass/fail signal for the bug (one that goes red on _this_ bug), you will find the cause; bisection, hypothesis-testing, and instrumentation all just consume it.

Spend disproportionate effort here. **Be aggressive. Be creative. Refuse to give up.**

### Ways to construct one, in roughly this order

1. **Failing test** at whatever seam reaches the bug: unit, `TestApp`, integration, e2e.
2. **CLI invocation** with a fixture input, diffing stdout/stderr/exit status.
3. **Headless screenshot / `--replay` recording** (see `chemviewer-verify` skill for offscreen Vulkan screenshots and replay scripts).
4. **Replay a captured trace** through the code path in isolation.
5. **Throwaway harness** exercising the bug code path directly.
6. **Property / fuzz loop** for intermittent wrong output.
7. **Bisection harness** (`git bisect run`).
8. **Differential loop** comparing old vs new version or two configs.
9. **HITL bash script** (last resort): drive human steps with `scripts/hitl-loop.template.sh`.

### Tighten the loop

Once you have _a_ loop, **tighten** it: faster (seconds, not minutes), sharper signal (assert the exact symptom), more deterministic.

### Non-deterministic bugs

The goal is a **higher reproduction rate** (loop 100×, narrow timing windows, stress).

### When you genuinely cannot build a loop

Stop and say so explicitly. List what you tried. Ask the user for access, a redacted captured artifact, or permission to add temporary instrumentation. Do **not** proceed to hypothesise without a loop.

### Completion criterion: a tight loop that goes red

Phase 1 is done when you can name **one command** you have **already run at least once** (show invocation and output) that is:

- [ ] **Red-capable**: asserts the **user's exact symptom**, goes red on this bug and green once fixed.
- [ ] **Deterministic**: same verdict every run (or high pinned repro rate).
- [ ] **Fast**: seconds, not minutes.
- [ ] **Agent-runnable**: unattended (or HITL via `scripts/hitl-loop.template.sh`).

No red-capable command, no Phase 2.

## Phase 2: Reproduce + minimise

Run the loop. Watch it go red as the bug appears. Confirm it matches the user's exact failure mode, reproduces consistently, and captures the exact symptom.

### Minimise

Shrink the repro to the **smallest scenario that still goes red**, cutting inputs/steps one at a time until every remaining element is load-bearing.

Do not proceed until you have reproduced **and** minimised.

## Phase 3: Hypothesise

Generate **3–5 ranked hypotheses** before testing any of them. Each hypothesis must be **falsifiable**:

> Format: "If <X> is the cause, then <changing Y> will make the bug disappear / <changing Z> will make it worse."

Show the ranked list to the user before testing (don't block if they are AFK).

## Phase 4: Instrument

Each probe must map to a specific prediction from Phase 3. **Change one variable at a time.**

- **Tag every debug log** with a unique prefix, e.g. `[DEBUG-a4f2]`. Cleanup becomes a single grep.
- **Perf branch**: measure first with a timing harness or profiler (`perf record`, `--profile`), then bisect. Measure first, fix second.

## Phase 5: Fix + regression test

Write the regression test **before the fix**, if there is a **correct seam** for it. (If no correct seam exists, flag that architectural finding explicitly.)

1. Turn the minimised repro into a failing test at that seam.
2. Watch it fail. If you forced red by mutating code or a fixture, `diff` against a pristine copy to prove the mutation landed.
3. Apply the fix.
4. Watch it pass.
5. Re-run the Phase 1 feedback loop against the original (un-minimised) scenario.

## Phase 6: Cleanup

Required before declaring done:

- [ ] Original repro no longer reproduces (re-run the Phase 1 loop)
- [ ] Regression test passes (or absence of seam is documented)
- [ ] All `[DEBUG-...]` instrumentation removed (`grep` the prefix)
- [ ] Throwaway prototypes deleted
- [ ] The winning hypothesis is stated in the commit message
