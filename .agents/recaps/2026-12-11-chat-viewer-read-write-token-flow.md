# Recap: chat viewer read/write/total token-flow summary

## Goal

Rework the Python chat viewer's timing summary (below the timings table at the
end of the trace, `tools/chat_viewer/`) from the old "unique in / out / output
split" lines into a **read vs write vs total** token view: how many tokens the
model *read* (context) vs *wrote* (output), with ratios. Iterate in Python
first; sync to the Svelte web viewer (`tools/chat_viewer_web/`) later once
happy.

Key conceptual decisions made along the way:

- **read** = what the model read: system/developer + user + tool outputs.
  **write** = assistant `.content` + `.reasoning_content` + tool_call args.
- `total_tokens` is a **running total** (last turn's context size), never a
  cross-turn sum — each turn's prompt re-counts all prior context.
- `write_tokens` **is** additive (sum of `predicted_tokens` across assistant
  messages).
- `read_tokens` is **derived**: `total − write` (backends report output per
  turn but not unique new input).
- Dropped the reasoning/tool-calls/content output breakdown from the summary
  (already visible in the table's `--all` columns + totals row).

## Work completed

All committed on `master` (author `qwen<wes.mcclure+qwen@gmail.com>`):

1. **`0f662b12d`** — replaced `OutputSplitStats` / `collect_output_split_stats`
   / `build_output_split_lines` in `tools/chat_viewer/timings_summary.py` with
   `TokenFlowStats` / `collect_token_flow_stats` / `build_token_flow_lines`.
   Summary now renders:
   ```
   read_tokens   10,400 ( 65%)
   write_tokens   5,500 ( 35%)
   total_tokens  15,900 (100%)
   write_tokens/read_tokens  0.53×
   read_tokens/write_tokens  1.89×
   ```
   (labels padded to 14 chars, counts right-aligned width 6, shares dimmed).
   Added experimental right-most `total` column (expanded/`--all` only).
   Call site updated in `tools/chat_viewer/__main__.py` (~line 1737).
   `tools/chat_viewer/METRICS.md` section rewritten.
2. **`b12796660`** — blanked the `total` column's totals-row cell (summing
   across turns would re-count cached context ≈ `total × n` messages).
3. **`78d47fe4c`** — `read_tokens` derived from the **last** turn's context:
   `total = entries[-1].timings.context_tokens` (existing DTO property:
   backend-aware full prompt incl. cached + predicted; llama-server
   `prompt_n` excludes `cache_n`, vLLM/SGLang `prompt_tokens` includes it),
   `write = Σ predicted_tokens`, `read = total − write`. Also fixed the
   `--all` `total` column to use `context_tokens` (was `prompt_tokens +
   predicted_tokens`, which under-reported llama-server rows, e.g. showed 480
   for a 124K context).
4. **`db17e590d`** — warning line under the summary + `highlight=False` on the
   summary prints in `__main__.py` (rich's default `ReprHighlighter` styled
   `/compact` as a file path → magenta via `repr.path`/`repr.filename` spans).
5. **`dce020f18`** — warning text now states the append-only-history
   assumption explicitly.

Tests: `tools/chat_viewer/timings_summary_test.py` — old output-split tests
replaced with token-flow tests (last-turn-context derivation, single-turn
equivalence, zero totals, exact rendered lines incl. warning, llama-server
cached-prompt cases, total column only in expanded mode, blank totals-row
cell). Suite: **186 passed, 21 skipped**.

## Current state

- Everything committed; working tree clean.
- `output_split.py` + `output_split_test.py` untouched and still passing —
  kept for future reuse (web viewer's `src/lib/output-split.ts` still uses the
  old logic; **web viewer not yet synced**).
- Pre-existing skipped tests in `timings_summary_test.py` ("Summary fixtures
  predate the current timing parser contract") left as-is; their header-list
  assertions are now doubly stale (missing `total` column) but skipped.

## Next steps (priority order)

1. User reviews the new summary over real traces (patterns: agentic
   tool-use = read-heavy; long-form gen / FIM / rewrite should approach 1×).
2. When satisfied: sync to the Svelte web viewer
   (`tools/chat_viewer_web/`, `src/lib/output-split.ts` and related).
3. Possible future enhancements discussed (not started):
   - `new_read_in(n) = input_tokens(n) − Σ predicted(1..n−1)` per message
     (telescopes to true new user/tool content; a decrease signals compaction;
     negative = proof). False positives from reasoning-not-resent in history.
   - Compaction detection structurally: diff `request_body.messages`
     fingerprints between turns (exact within a trace); cross-trace
     compaction is unknowable from one trace.
   - Future cheap tracking: per-message **char counts** sidecar (no
     tokenizer; `(role, chars)` fingerprints diff like git); background/async
     tokenizer enrichment (vLLM/SGLang/llama-server all expose `/tokenize`),
     content-hash cached, viewer merges sidecar when present and falls back to
     derived read/write otherwise.

## Gotchas

- `AssistantMessageTimingsDTO` (in `timings.py`): `prompt_tokens` semantics
  differ by backend — llama-server `prompt_n` = **new input only** (excludes
  `cache_n`); vLLM/SGLang `prompt_tokens` = cached + non-cached. Use
  `input_tokens` / `context_tokens` properties for inclusive prompt.
- `parse_timings_from_message` requires `role: "assistant"` in the dict
  (KeyError otherwise — bit the new llama-server tests).
- rich gotchas: default `ReprHighlighter` colors `/word` as a path (magenta);
  print explicit-colored lines with `highlight=False`. Markup padding must be
  applied to the plain string before wrapping in color tags (width math).
- Env: run tests with the repo `.venv` (`.venv/bin/python -m pytest
  tools/chat_viewer/`); system python lacks `wes` and fails collection of
  unrelated modules. Tests use `_test.py` suffix; prefer splitting tested code
  into modules; pytest with plain `assert` + projections, no `self.assert*`.
- Python prefs: snake_case, PascalCase classes, type hints, `list[]` over
  `List[]`, `py_compile` for syntax checks.
- User keeps `×` for ratios (mockup used `x`; kept existing convention —
  confirmed fine).
- Verified against real trace:
  `~/repos/github/g0t4/datasets/ask_traces/agents/2026-06/2026-06-01_005/1780300277-trace.json`
  (llama-server; final render: read 103,046 / write 21,721 / total 124,767).
- Commit style: `git commit --author="qwen<wes.mcclure+qwen@gmail.com>"`,
  commit when done without being asked.
