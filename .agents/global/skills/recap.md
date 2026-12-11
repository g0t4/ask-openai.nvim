---
description: save a recap of the conversation so far to .agents/recaps as a single markdown file, dated up front with a short summary title
---

Write a recap of the conversation so far to a **single markdown file** in the
`.agents/recaps/` directory (create it if missing).

## File naming

- Filename: `<YYYY-MM-DD>-<summary-words>.md` — the date up front, then a short
  kebab-case summary of the session's topic.
  - Example: `2026-12-10-append-only-jsonl-and-slash-compact.md`
  - Keep the summary words terse (a few words, like a commit subject).

## File contents

- Title the document (H1) with a short descriptive title, e.g.
  `# Recap: append-only JSONL trace + slash-command skills`.
- Frontmatter is not required; the date lives in the filename.
- Recap, densely and factually:
  1. **Goal** — what the user was ultimately trying to accomplish.
  2. **Work completed** — concrete changes/findings/decisions with exact file paths.
  3. **Current state** — what is done, uncommitted, broken, or half-done.
  4. **Next steps** — what remains, in priority order.
  5. **Gotchas** — quirks, constraints, user preferences discovered along the way.
- No preamble or sign-off — output only the recap file, then confirm the path written.
