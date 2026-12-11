---
description: update an existing recap in .agents/recaps/ to reflect work done since it was last current (append commits, refresh current state / next steps / gotchas)
---

Recaps in `.agents/recaps/` are **compressed saved threads**: dense, resumable
snapshots of ONE work topic, written so a fresh session with zero memory (e.g.
a new trace started after `/compact`) can resume the work from the recap alone.

`/update_recap` = bring an existing recap up to date. Update the file in place;
do NOT create a new file unless none exists for this topic (then follow the
`/recap` skill to create one) or the user explicitly asks.

## Steps

1. **Identify the target file** — the one the user names, or the one matching
   the current thread. If ambiguous, pick the most recently modified
   `.agents/recaps/*.md` and say which you chose.
2. **Find what changed since** — compare the recap against `git log` (use the
   commit hashes already mentioned in the recap as the baseline) plus anything
   uncommitted / live-verified by the user.
3. **Update in place, keeping the five-section structure**:
   1. **Goal** — extend only if the topic's scope grew.
   2. **Work completed** — APPEND bullets: `` `<short-hash>` — <what changed,
      exact file paths, key decisions, test counts> ``. Never rewrite history
      that already happened unless it is factually wrong.
   3. **Current state** — REWRITE to reflect reality: committed vs uncommitted,
      which test suites pass/fail (including known pre-existing failures),
      anything the user has verified live.
   4. **Next steps** — REWRITE in priority order; drop items that are done.
   5. **Gotchas & constraints** — ADD newly discovered quirks (tool pitfalls,
      API surprises, user preferences); FIX stale bullets rather than leaving
      contradictions behind.
4. **Keep it dense and factual** — exact paths, hashes, test commands, numbers.
   No preamble or sign-off.
5. **Confirm** the path updated and a one-line summary of what changed.

## Rules

- One recap = one thread/topic. Unrelated changes belong in their own recap —
  never bloat a recap with drive-by work just because it happened in the same
  session.
- Write for a reader with zero memory: they must be able to resume the work
  from the recap alone (that is the whole point — recaps are how threads get
  resumed after `/compact` or in a fresh trace).
- Keep the filename convention `<YYYY-MM-DD>-<summary-words>.md`; do not rename
  unless asked.
