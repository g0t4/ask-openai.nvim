---
description: compact the conversation so far into a handoff summary (the conversation then restarts from that summary)
---

The conversation history is about to be replaced by a summary to free up context.

Produce a single, self-contained handoff summary of everything so far, so a fresh
assistant instance can continue seamlessly. Structure it as:

1. **Goal** — what the user is ultimately trying to accomplish.
2. **Work completed** — concrete changes, findings, and decisions made (with exact file
   paths / names).
3. **Current state** — where things stand right now (tests passing/failing, what is
   uncommitted, what is half-done).
4. **Next steps** — what remains to be done, in priority order.
5. **Gotchas & constraints** — user preferences, environment quirks, things that bit us.

Rules:

- Be dense and factual; no preamble or sign-off — output only the summary.
- Preserve exact identifiers (file paths, function names, commands, error messages).
- Prefer bullet points over prose.
