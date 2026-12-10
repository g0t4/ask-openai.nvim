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
  - PHASE=flood|flood_dummy|real|dummy|all, env TOTAL/ARRIVAL_MS/FOLD_MANUAL
- `wip/perf/fold_probe.lua` - isolates set_lines cost under fold/wrap settings.
- Run: `nvim --headless -u NONE -c 'luafile wip/perf/<script>.lua'` (self-quits).
- NOTE: headless has NO screen redraw, so real on-screen lag is WORSE than
  these numbers (redraw of 3000 wrapped lines + treesitter if filetype=md).

### 1. Per-token cost grows linearly with buffer size (O(n) per token = O(n^2) total)
stream_perf_bench, replace mode, nvim 0.12.5 headless:
- 1-250 lines:     avg 1.6 ms/token
- 2751-3000 lines: avg 37.5 ms/token   (x22.9 slowdown vs start)
Once service time exceeds the token arrival interval, the update queue backs up
and the UI falls further behind every token = "starts fast, then gets laggy".

### 2. Phase breakdown at 3000 lines (per full token tick)
- full tick (rebuild builder + replace):   39.5 ms
- LinesBuilder rebuild:                     2.7 ms
- set_lines on the DISPLAYED buffer:       34.1 ms  <-- BOTTLENECK
- set_lines on a HIDDEN buffer:             0.4 ms  (87x cheaper)
- extmark clear+set (120 marks):            0.1 ms  (NOT the problem)
- scroll cursor to end:                     0.004 ms (NOT the problem)

### 3. ROOT CAUSE: foldmethod = "expr" (set in AgentWindow.new)
fold_probe: nvim_buf_set_lines(3000 lines) on the displayed buffer:
- as-is (foldmethod=expr, foldenable, wrap): 32.9 ms
- foldenable=false:                           32.9 ms (no help)
- foldmethod=manual:                           0.42 ms  <-- 78x faster!
- wrap=false (foldexpr on):                   31.9 ms (no help)
Measured 3000 foldexpr evaluations for ONE set_lines on a 3000-line buffer:
every line's foldexpr (v:lua.MyAgentWindowFolding -> scans all folds) runs on
EVERY token write. This is the dominant cost.

### 4. Lag reproduced & quantified (FLOOD phase: 2500 tokens delivered instantly)
| variant                          | total wall | last-25% lag avg | last-25% service |
|----------------------------------|-----------:|-----------------:|-----------------:|
| REAL path (foldexpr)             |  39.2 s    |     30,207 ms    |        27.4 ms   |
| REAL path (foldmethod=manual)    |   3.2 s    |      2,456 ms    |         2.2 ms   |
| DUMMY plain buffer (append)      |   0.04 s   |         34 ms    |         0.002 ms |
- REAL lag climbs 0.8s -> 5.7s -> 15.5s -> 30.2s across the run (backlog grows).
- foldmethod=manual removes ~92% of the per-token service cost (27.4 -> 2.2 ms).
- The residual 2.2 ms/token is the O(n) whole-turn rewrite itself
  (set_lines + builder rebuild over the whole turn, every token).
- DUMMY proves the buffer layer is innocent: it's window/fold/rewrite overhead.
- In real streaming (open-loop arrival), lag only grows while
  service > inter-token interval; on long traces service is 27+ ms headless
  (more on-screen with redraw), which saturates typical 10-30 ms token cadence.

### 5. Regression dating ("it never felt this bad long ago")
- foldexpr introduced: cf5110cd3 "simplify folding with foldexpr?" (2025-11-13)
  then 1b62ba84f "switch to using foldexpr to simplify folding" (2025-11-14).
- Before that, folds were managed manually (no per-line expr eval per write).
- TODO: run stream_perf_bench against worktrees before/after 1b62ba84f to confirm.

### Candidate fixes (re-test with wip/perf/stream_lag_bench.lua)
- A. foldmethod=manual + explicit fold bookkeeping (or foldenable=false during
   streaming, re-enable after). EXPECTED: ~12x service reduction (measured).
- B. Stop rewriting the whole turn per token: append incrementally and only
   re-style the tail block's extmarks. Kills the residual O(n) cost.
- C. Coalesce/throttle token updates (e.g. per ~30ms or per line).
- D. Retest filetype=markdown (currently commented out in window.lua):
   treesitter re-parse per token would add MORE cost on top; keep it off
   unless needed, or scope highlighting.

### Still TODO
- [ ] implement + measure fix A (foldmethod=manual) in the real window
- [ ] implement + measure fix B (incremental append)
- [ ] confirm pre-foldexpr revisions are faster via git worktree + bench
- [ ] on-screen confirmation: existing <leader>abs simulation (buffers_integration_test.lua)
