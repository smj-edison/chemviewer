# chemviewer

## Working here

- Drive the codebase proactively: make routine design decisions, record plans in `docs/PLAN.md` and settled choices in `docs/DECISIONS.md`, and make small, logical commits. The user provides domain knowledge and design critique.
- Change files with Edit and Write; keep each shell command to one short step (no loops, long `&&` chains, heredocs, or inline scripts).
- Build and test with `zig build test --error-style minimal`: the default repeats full command lines on errors.
- `src/app/App.zig` is long: find the functions you need, then read those line ranges.
- To test App behaviour without a window, use `TestApp` at the end of `src/app/App.zig`.
- Detect file formats and companion files by content (magic), never by hardcoded filenames or extensions.
- Keep our own data model, formats, and APIs strict and correct by construction (no Postel's law or fuzzy matching internally; tolerance belongs only at external file-parsing boundaries).
- Read `docs/feature-requests.md` at session start and when finishing work; add *italic* status notes without rewording items, and tick them when done.
- Stage files by name rather than `git add -A`: the user may edit files (like `docs/feature-requests.md`) concurrently.
- Reviewing code: check it against `CODING_STANDARDS.md`.
- In a new clone, run `git config core.hooksPath .githooks`.

## Agent skills

Workspace skills live under `.agents/skills/` (`chemviewer-verify` for headless screenshots, `--replay`, Vulkan validation, and profiling; `chemviewer-viz` for colour, contrast, scaling, and GaussView mouse conventions) and `.agents/plugins/mattpocock-skills/` (engineering workflow skills wired to `docs/agents/`).

### Issue tracker

Specs and tickets are local markdown under `.scratch/`; `docs/feature-requests.md` is the user's inbox. Before closing a ticket, and for everything else about them, see `docs/agents/issue-tracker.md`.

### Triage labels

The five default roles, recorded as `Status:` lines. See `docs/agents/triage-labels.md`.

### Domain docs

Single-context; decisions are in `docs/DECISIONS.md`. See `docs/agents/domain.md`.
