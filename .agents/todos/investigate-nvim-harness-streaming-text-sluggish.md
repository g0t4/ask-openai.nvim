## ideas for what to check

1. first test is to toggle filetype=md on/off and try to reproduce sluggish behavior either way (on or off)
  - when did I set markdown filetype?
  - given it is a terminal window couldn't we use ansi escape sequences to color code permanently?

2. also drop extmarks?

3. TODO did I stop folding output too?
  - add back folding if I removed it?

## TODO - ask Qwen to repro (measure it!) it

## FINDINGS (measured, headless harness in wip/perf/)

### Harness
- `wip/perf/stream_perf_bench.lua` - streams N tokens through the REAL
  `replace_with_styled_lines_after` path; buckets per-token cost by buffer size.
- `wip/perf/stream_lag_bench.lua` - producer/consumer lag bench:
  - open-loop arrival (timer + vim.schedule like the SSE handler)
  - FLOOD phase: all tokens delivered instantly; lag = display backlog
  - PHASE=flood|flood_dummy|real|dummy|all, env TOTAL/ARRIVAL_MS/FOLDMETHOD/FOLDS_EVERY
- `wip/perf/fold_probe.lua` - isolates set_lines cost under fold/wrap settings.
- Run: `nvim --headless -u NONE -c 'luafile wip/perf/<script>.lua'` (self-quits).
- NOTE: headless has NO screen redraw AND no wrap layout, so real on-screen
  lag is dominated by things these numbers don't model (redraw of wrapped
  lines, treesitter if filetype=md). Use the <leader>abs sim for on-screen
  confirmation.

### 1. Per-token cost grows linearly with buffer size (O(n) per token = O(n^2) total)
stream_perf_bench (replace mode):
- BEFORE (foldexpr): 1.6 ms/token @250 lines -> 37.5 ms/token @3000 (x23)
- AFTER (manual):    0.14 ms/token @250 -> 3.0 ms/token @3000 (x21, but 12x cheaper absolute)
Once service time exceeds the token arrival interval, the update queue backs
up and the UI falls further behind every token = "starts fast, then gets laggy".

### 2. PHASE BREAKDOWN at 3000 lines (per full token tick, foldexpr era)
- full tick (rebuild builder + replace):   39.5 ms
- LinesBuilder rebuild:                     2.7 ms
- set_lines on the DISPLAYED buffer:       34.1 ms  <-- BOTTLENECK
- set_lines on a HIDDEN buffer:             0.4 ms  (87x cheaper)
- extmark clear+set (120 marks):            0.1 ms  (NOT the problem)
- scroll cursor to end:                     0.004 ms (NOT the problem)

### 3. FOLD STORY (corrected - read this twice)
a) foldmethod=expr evaluated foldexpr for EVERY line on EVERY set_lines
   (3000 evals per write on a 3000-line buffer). In the BENCH this was
   catastrophic (27-37 ms/write) because _G.MyAgentWindowFolding was nil
   (bench doesn't require frontend.lua) => per-line ERROR handling dominated.
   CAVEAT: that specific 78x/30s number is a harness artifact - with a clean
   foldexpr, expr costs only ~+1.3 ms per 2500-line write (measured:
   service 3.14 ms expr vs 1.88 ms manual). Still grows with tracked-fold
   count (expr fn scans all folds per line) and is pure overhead.
b) THE REAL BUG: WindowController:buffer() returned a FRESH
   BufferController0Indexed per call, so `.folds` NEVER persisted:
   - MyAgentWindowFoldingForLine read an empty list every evaluation
     => **folds never rendered in the agent window at all** (paying full
        foldexpr cost for nothing)
   - trace_restorer's `buffer().folds` writes were silently dropped
   FIXED: buffer() now caches the controller per window.
c) FIX APPLIED: foldmethod=manual (window.lua) + reapply in
   replace_with_styled_lines_after: zE (clear residue - set_lines leaves
   unpredictable fold residue, measured) then re-create each tracked range
   via `{s}GV{e}Gzf` (linewise-visual zf).
   - `:N,Nfold` does NOTHING for single-line ranges (measured) - use zf.
   - foldclosed() NEVER reports single-line folds (API quirk, even in expr
     mode) - verify those with vim.api.nvim_win_text_height(win, {}).all:
     a folded wrapped long line collapses the display height (38 -> 25).
   - VERIFIED: multi-line folds foldclosed-report + survive replaces across
     turns; single-line folds collapse wrapped lines; no duplicate folds;
     pre-turn folds survive mid-buffer replaces.

### 4. Lag quantified (FLOOD phase, 2500 tokens delivered instantly)
| variant                              | total wall | last-25% lag | last-25% service |
|--------------------------------------|-----------:|-------------:|-----------------:|
| expr + nil fn (original artifact)    |  39.2 s    |   30,207 ms  |        27.4 ms   |
| expr + clean foldexpr                |   4.5 s    |    3,481 ms  |         3.14 ms  |
| **manual (SHIPPED)**                 |   2.7 s    |    2,090 ms  |         1.88 ms  |
| manual + 50 folds tracked            |   3.9 s    |    3,030 ms  |         2.71 ms  |
| DUMMY plain buffer (append)          |   0.04 s   |       34 ms  |         0.002 ms |
- Residual cost after the fold fix = the O(n) whole-turn rewrite itself
  (set_lines + builder rebuild over the whole turn, every token).
- Fold reapply with 50 tracked folds adds ~0.8 ms/token; folds accumulate
  across the whole conversation (keep_folds), so this grows with history
  length - another reason for the append-only redesign below.

### 5. Regression dating ("it never felt this bad long ago")
- foldexpr introduced: cf5110cd3 "simplify folding with foldexpr?" (2025-11-13)
  then 1b62ba84f "switch to using foldexpr to simplify folding" (2025-11-14).
- The fresh-per-call buffer() (dead folds) likely came with the controller
  merge 217252acf "merge buffer controllers" - TODO confirm with git log -S.
- Net: since mid-Nov the chat window paid per-write foldexpr cost for folds
  that never rendered. Manual switch removes the cost AND makes folds real.

## NEXT STEPS (agreed direction)

1. SHIPPED (this change): foldmethod=manual + zE/zf reapply + cached
   buffer controller. Re-measured: see tables above.
2. TODO double-back (the big one): **append-only for new tokens** until the
   full message is rx'd, then **redraw ONCE with the full message** (styles,
   folds, response_stats), then move on and **never touch it again**.
   Kills the O(n) per-token rewrite entirely.
3. Streaming styling plan (user):
   - partial message streaming tokens: **do NOT style at all** - just dump
     lines in and move on (cheap append, no extmarks, no folds, no builder
     rebuild)
   - when lines are fully done: **style on final completion only** (one
     redraw with full styling)
4. On-screen confirmation: run <leader>abs sim (buffers_integration_test) in
   the real nvim to feel the difference + measure redraw-dominated cost
   headless can't see.
5. Pre-existing test failure (unrelated to folds): trace_restorer_test 2
   failures - test mock has `buffer` as a table, restorer calls it as a
   method (`attempt to call method 'buffer'`). Fix the mock or the restorer.
6. Consider: set window/buffer options via nvim_set_option_value({win=...})
   instead of vim.opt_local in AgentWindow.new (opt_local hits whatever
   window is current - fragile if new() ever re-runs against an open window).
7. Consider: reapply only folds in/after the replaced region instead of
   zE-all (avoid O(all folds) per token as history grows) - or let fix #2
   make this moot.
