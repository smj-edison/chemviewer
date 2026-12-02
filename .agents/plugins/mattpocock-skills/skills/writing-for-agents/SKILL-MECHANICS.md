# Skill Mechanics (Antigravity)

The skill-specific companion to [SKILL.md](./SKILL.md).

## Discovery & Frontmatter

In Antigravity, skills live under `.agents/skills/<name>/SKILL.md` or `.agents/plugins/<plugin>/skills/<name>/SKILL.md`.

Only `name` (lowercase, hyphenated) and `description` are injected into the model's context at startup (progressive disclosure). The body and sibling reference files are loaded via `read_file` only when activated.

- Keep `SKILL.md` concise; push bulky reference material into sibling `.md` files linked with relative paths.
- Put executable helpers in a `scripts/` subdirectory and link them relatively.
- Cross-skill composition in Antigravity uses relative links (e.g., `Read [tdd](../tdd/SKILL.md)`) rather than a separate Skill tool.
- Validate plugins with `agy plugin validate <plugin-dir> --strict`.
