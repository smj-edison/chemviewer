# Logic Prototype

A single, self-contained HTML file (plain HTML/CSS/JS, no framework/bundler/server) that lets anyone drive a state model by clicking buttons.

## Process

1. **State the question** at the top of the page in a visible intro paragraph.
2. **Isolate the logic in a portable module**: one pure `<script>` block (reducer, state machine, or pure functions) with no DOM access so it can lift cleanly into the real codebase later.
3. **Build the shareable HTML shell** using domain language from `GLOSSARY.md`:
   - Title + question
   - Current state panel (labelled fields, updated after every click)
   - Free-play buttons (one per action)
   - Guided walkthrough tabs for happy path, edge cases, and illegal actions
4. **Hand it over** and iterate on feedback.
5. **Capture the answer** and fold the validated logic into production code; keep the HTML shell out of `main`.
