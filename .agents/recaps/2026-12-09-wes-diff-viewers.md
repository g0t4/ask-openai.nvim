# Recap: wes.diff side-by-side for the viewers (session 2026-12-09)

## Big-picture goal

The Edit Predictions TLDR should show the suggested edit the way `wes-diff -y`
shows a change — numbered side-by-side columns with word-level emphasis — in
both the python and web chat viewers, instead of hand-rolled `-`/`+` rows.
Longer term: the web viewer gets a TypeScript port of the `wes.diff`
rendering core (from the dotfiles repo's `wes_package`) so both viewers stay
in parity without shelling out.

## Final state (as of this session)

Commits (oldest first):
- `566f7ca` viewers: python Edit Predictions TLDR renders via `wes.diff` side-by-side
- `e697e53` web: port `wes.diff` side-by-side to TS; Edit Predictions TLDR renders like `wes-diff -y`
- `8d9d9bb` web: stop trimming the Edit Predictions completion (anchor-indent bug)
- `99ca282` web: stop trimming the FIM completion too
- `e4f715f` AGENTS.md: never trim model output before aligning/splicing/diffing

**The contract: the patch.** Alignment (`find_edit_prediction`) already knows
exactly which buffer lines the edit replaces/inserts, so both viewers build a
unified patch (`--- code shown` / `+++ with suggestion` + one hunk, 10 lines
of context) and render *through* the wes-diff pipeline. The patch — not the
renderer — is what keeps python and web consistent; it was verified
byte-identical between the two implementations for the same trace.

**Python** (`tools/chat_viewer/`):
- `edit_prediction.py`: `build_edit_patch(prompt, completion, context_lines=10)`
  — uses `difflib.unified_diff` as a patch serializer (the matcher is barely
  needed here; see "Next steps"). Removed `word_diff_spans`/`word_diff_sides`
  (dead once wes.diff does word emphasis; web has its own TS copy).
- `__main__.py`: `print_edit_prediction_diff` renders via
  `wes.diff.side_by_side.render_side_by_side` → `Text.from_ansi(..., soft_wrap=True)`.
  `wes_package` is installed in the repo `.venv` (editable, from
  `~/repos/github/g0t4/dotfiles/tools/wes_package`).

**Web** (`tools/chat_viewer_web/`):
- `src/lib/wes-diff/side-by-side.ts` — TS port of `wes/diff/side_by_side.py`:
  `parsePatchSections`, `alignedLines` (indent-insensitive pairing incl. the
  shifted re-indent edit), `wordSegments`, `fileHeading`, `renderSideBySide`.
  Includes a port of difflib's `SequenceMatcher` (autojunk off) because jsdiff
  finds equally-valid-but-different matches and parity is the point.
  Divergence from python: no ANSI/rich/terminal-width layout — it returns a
  structured block model; wrapping is left to CSS.
- `src/components/SideBySideDiff.svelte` — renders the block model with
  Tailwind classes (matches the old preview's red/green emphasis styles).
- `src/lib/edit-alignment.ts`: `buildEditPatch(prompt, completion,
  contextLines?)` — hand-builds the single hunk (no matcher needed; the span
  is known). `''` = suggestion changes nothing, `null` = no anchor matched.
- `EditPredictionPreview.svelte` — renders `buildEditPatch` through
  `SideBySideDiff`; fallbacks: unaligned (show raw completion) / identical note.
  `computeWordDiff` in `patch-parser.ts` stays for Fim/Rewrite previews.

## Gotchas (all bitten, all fixed — don't re-bite)

1. **Never trim model output before aligning** — `.trim()` on the assistant
   response stripped the anchor line's indentation; exact-line anchor matching
   then latched onto a later identical line and a real edit rendered as
   "identical to the code shown" (trace `1796695530`, lines_builder.lua).
   App.svelte is now trim-free; AGENTS.md documents the rule. Trim at the
   render edge only, never on alignment data.
2. **Empty replaced span** — a trailing echo starting *at* the anchor leaves
   `replace_end_line == insert_line`: treat as pure insertion, not a replace
   (`replaces_lines && replace_end > insert_start` in both builders).
3. **difflib's trailing sentinel** — `get_matching_blocks` ends with a
   `(len a, len b, 0)` block; without it the final gap (trailing replace) is
   dropped. The TS SequenceMatcher port includes it.
4. **Node TS stripping** — `node --test` on `.ts` rejects constructor
   parameter properties (`constructor(private x)`) and other non-erasable syntax.
5. **`.gitignore` boilerplate `lib/`** silently swallowed the new
   `src/lib/wes-diff/` dir; fixed with a targeted negation
   (`!tools/chat_viewer_web/src/lib/`). Watch for this when adding dirs.
6. **Pure-insertion position** — insertion anchored *on* the cursor line lands
   *after* that line in the patch (mid-line column is an editor detail a line
   diff can't show; documented in code).

## Test status

- python: `pytest tools/` — 278 passed (incl. 4 `build_edit_patch` tests).
- web: `npm test` from `tools/chat_viewer_web` — 41 passed (parser, alignment,
  shifted-edit pairing, word segments, headings, `buildEditPatch`, trim trap).
- `npx vite build` green; tsc has 3 pre-existing errors (highlight.ts,
  timings-summary.ts) unrelated to this work.
- Smoke-verified against trace `1796695530` end-to-end through the web
  pipeline, and python output byte-identical to `wes-diff -y` on the same patch.

## To resume / next steps (in rough priority)

1. **Patch build needs no matcher** — python's `build_edit_patch` could drop
   `difflib.unified_diff` for the same manual single-hunk construction the TS
   version uses (deterministic, simpler). The only real decision left is the
   context window (currently symmetric 10/10; candidates: anchor-aware context,
   whole-buffer mode with `context_lines=None`).
2. **Renderer-agnostic core in `wes_package`** — extract sections → aligned
   rows → word segments as a model, with thin ANSI/Svelte renderers on top, so
   future ports are cheap. The TS port proved the split is natural.
3. **Parity tests across languages** — golden patch fixtures rendered by both
   suites (python + TS), so parity is tested, not assumed.
4. **FIM/Rewrite previews on side-by-side** — they still use the old word-diff
   rows; the `SideBySideDiff` component could take over (FimPreview splices
   old/new text, so it's the same patch-build problem).
5. **Trace debugging helper** — a `wes-diff --from-patch`/stdin path so either
   viewer can dump its patch and render it with the real CLI for comparison.
6. **Anchor matching flexibility** — considered indentation-insensitive anchor
   fallback; rejected for now (false-anchor risk), keep exact-line.

## Notes

- User values small pair-reviewed steps + git revert over big atomic changes.
- Whitespace-is-syntax rule is in AGENTS.md; treat it as repo law.
- `wes_package` lives in the dotfiles repo; changes to `wes.diff` itself happen
  there, then both viewers benefit. The TS port intentionally does *not* import
  from dotfiles — it's a standalone copy under `src/lib/wes-diff/`.
- The planned "codex summit" conversation: lessons learned + next steps for the
  diff library; items 1–3 above are the agenda.
