---
description: save a recap of the conversation so far to .agents/recaps as a single markdown file, dated up front and titled by model
---

Write a recap of the conversation so far to a **single markdown file** in the
`.agents/recaps/` directory (create it if missing).

## File naming

- Filename: `<YYYY-MM-DD>-<model-name>.md` — the date up front, then the model name.
  - Example: `2026-12-10-claude-sonnet-4-5.md`
  - Use today's date and *your own* model identifier (e.g. from the system context).
  - If a file for today + your model already exists, overwrite it with the latest recap.

## File contents

- Title the document (H1) with the model name, e.g. `# Recap: claude-sonnet-4-5`.
- Frontmatter is not required; the date lives in the filename.
- Recap, densely and factually:
  1. **Goal** — what the user was ultimately trying to accomplish.
  2. **Work completed** — concrete changes/findings/decisions with exact file paths.
  3. **Current state** — what is done, uncommitted, broken, or half-done.
  4. **Next steps** — what remains, in priority order.
  5. **Gotchas** — quirks, constraints, user preferences discovered along the way.
- No preamble or sign-off — output only the recap file, then confirm the path written.
