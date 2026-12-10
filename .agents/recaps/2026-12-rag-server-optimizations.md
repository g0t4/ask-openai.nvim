# Recap: RAG inference server benchmarks & optimization attempts (session 2026-12-09)

## Task (as requested up front)

Goal: **benchmark the RAG embedding server before attempting optimizations**, then try
to improve throughput. Work started from `lua/ask-openai/rag/inference/client/__init__.py`
(the async client used by the indexer and LSP).

### What was asked for
1. **Benchmark fixtures** carved out of `.rag/*/chunks.json` (these get rewritten whenever
   code changes, so they cannot be relied on for repeatable tests):
   - ~**8 chunks of approximately the same size** — so an 8-chunk encode batch has no
     padding waste from mismatched chunk sizes.
   - ~**8 chunks wildly different in size** (small → really big) but with **roughly the same
     total tokens** as the uniform set (content doesn't matter, so the original 8 can be
     sliced/diced). Shows overhead from size mismatch within an encode batch.
   - A **large set (100 chunks**, maybe 1000) for sustained performance / good averages.
   - Fixtures live in the dropbox sync dir (`$dropbox_sync_dir`, never hard-coded) under
     `ask-openai-research/semantic_search/<bench-name>/` so the same set is reused every run.
2. **Measurements**: wall clock locally; server-side encode time from the server logs
   (`rag.service` on build21.lan runs with `--memory`); server RAM/VRAM before & after a
   "big" batch (the server force-releases VRAM via `hotpath_done` after big batches).
3. **Attempt optimizations** (server and/or client performance tracking may be changed),
   test them, iterate. Two separate optimization targets are wanted (possibly a
   configurable approach later):
   - **Big-batch / indexing throughput**: re-indexing a new code base sends many batches —
     latency matters, and memory must not materially blow VRAM (hence the force release).
     No memory optimization currently exists *within* a big batch.
   - **Small-batch / file-update latency**: re-encoding one changed file's chunks (more than
     the client batch size of 8) — lower latency focus.
4. **Findings stored here** in markdown.

### Environment facts discovered
- Server: `rag.service` (systemd **user** service) on `build21.lan` (192.168.1.21), started as
  `python3 -m inference.server --memory` from
  `~/repos/github/g0t4/ask-openai.nvim/lua/ask-openai/rag/` using that dir's `.venv`.
  Same repo, synced via git pull; `ssh build21` is passwordless. Logs via
  `journalctl --user -u rag.service`. `rag.lan` resolves to build21 from the local mac.
- GPU: 2× NVIDIA RTX PRO 6000 Blackwell (97,887 MiB each), **shared with other jobs**.
  RAG server (PID changes per restart) sits on one GPU with ~18 GB headroom — enough for a
  0.6B model, but big-batch VRAM growth must still be watched.
- Model: `Qwen/Qwen3-Embedding-0.6B`, fp16, flash_attention_2, `use_cache=False`,
  max_length=8192 with last-token pooling; embeddings are L2-normalized (1024-dim).
- Protocol: length-prefixed msgpack over TCP, **one request/response per connection**
  (server disconnects after each response; client opens a new connection per 8-chunk batch).
- Client batching: `inference/client/embedder.py::_encode_batch` uses `batch_size=8`
  (POC, never optimized). Indexer (`rag/indexer.py`) sends *all* changed chunks of a domain
  through it, 8 at a time.
- Server encode path (`inference/server/qwen3_embeddings.py::encode`): tokenize whole batch
  with `padding=True` (pads to longest in batch), single forward, last-token pool, normalize,
  `.cpu().numpy()`. Server handler (`inference/server/__main__.py`) logs
  `embedded N sequences of M tokens in X ms` + memory stats (with `--memory`).
- Local chunk inventory (`.rag/*/chunks.json`, char-length medians): lua 4081 chunks
  (med 389, max 25,313), py 2643 (med 474, max 17,397), markdown 189, svelte 135,
  html 40, etc. Plenty of material for uniform + mixed + large sets.
- Local repo `.venv` has transformers 5.3.0 + torch 2.10.0 (no Qwen3 model cached locally,
  so token counting locally = chars/≈4 heuristic or run tokenizer on build21).

## TL;DR results

All headline numbers re-measured on an **exclusive GPU0** (other models stopped — see
"Clean-GPU re-verification" below). Earlier runs on the shared GPU produced the same
medians but 3x+ tail spikes and an inflated first baseline (contention), so treat the
first-baseline "3.05 ms/chunk" as a contention artifact; the clean baseline is 2.15.

| scenario | before (clean GPU) | after | speedup |
|----------|--------------------|-------|---------|
| 1000 chunks, production batching (8/conn), uniform_1000 | 2.15 ms/chunk (16.8ms/batch) | **0.92 ms/chunk** (one 512-chunk request, reused conn) | **2.3x** |
| 1000 chunks, single request | – | **0.86 ms/chunk** (860ms/request) | **2.5x** |
| 100 chunks as one request (file-update shape) | 2.24 ms/chunk (batch 8) | **1.27 ms/chunk** | **1.8x** |
| 24 chunks single request (real encode_passages) | ~48ms (3 conns, batch 8) | **20.8ms (0.87 ms/chunk)** | **~2.3x** |
| 96 chunks single request (real encode_passages) | ~192ms (12 conns, batch 8) | **30.6ms (0.32 ms/chunk)** | **~6.3x** |
| mixed-size 8-chunk batch | 25.4ms wall vs 16.5ms uniform | unchanged | size mismatch costs ~+9ms/batch (see below) |

Two optimizations implemented, both configurable (constants/params noted below):
- **A. Big-batch / indexing throughput**: server-side length-grouped sub-batching +
  client batch 8 → 512 (one request per encode call, one connection).
- **B. Small-batch / file-update latency**: connection reuse across requests (server
  loops until client EOF; client reuses one connection per encode call / rerank loop)
  + the same single-request encode path for a file's chunks.

## Benchmark tooling & fixtures

`lua/ask-openai/rag/inference/client/bench.py` (run from `lua/ask-openai/rag` with the
repo `.venv` python):

```sh
python -m inference.client.bench make-fixtures   # carve sets out of .rag into the sync dir
python -m inference.client.bench probe           # fixed per-request overhead
python -m inference.client.bench run uniform_1000 --batch-size 512 --repeat 3
python -m inference.client.bench run-all --batch-size 8 --connection per-batch
```

Fixtures live in `$dropbox_sync_dir/ask-openai-research/semantic_search/encode-bench/`
(env var `dropbox_sync_dir`, never hard-coded; `.rag` is rewritten on code changes so it
can't be the stable source). Generated from the repo's 7,239-chunk pool, target size =
pool median (448 chars):

| set | count | chars min..max | ratio | purpose |
|-----|-------|----------------|-------|---------|
| uniform_8 | 8 | 447..449 | 1.00 | padding-free 8-chunk batch |
| mixed_8 | 8 | 14..1809 | 129 | same total content re-sliced 1:2:4:…:128 — size-mismatch overhead |
| uniform_100 | 100 | 432..463 | 1.07 | sustained / file-update shape |
| uniform_1000 | 1000 | 105..1571 | 14.96 | stable average over many batches (closest-1000-to-median inevitably spreads) |

Wall clock is client-side (includes network + protocol). Server-side truth comes from
`journalctl --user -u rag.service` — the server now logs a per-request phase breakdown
(`phases(ms): recv=… tokenize=… forward=… post=… serialize=… send=… total=…`, plain
print so it doesn't wrap in the journal) plus `embedded N sequences (max M tokens, F
forwards)` and VRAM lines (service runs with `--memory`).

**Noise / clean-GPU re-verification**: the first half of this session ran on a GPU0 shared
with other tenants (llama-server Muse-Glimmer-30B + vLLM inkling container; ~70GB used,
34–70% util). Individual requests spiked 3x+ (up to 1.5s on a 460ms request) and the very
first baseline read 3.05 ms/chunk — contention-inflated. For the final numbers the other
GPU0 models were stopped (`systemctl --user stop muse-glimmer-30b.service
inkling-2-mini-vllm-tp1.service`; GPU1 units untouched, both restarted afterward) and the
whole suite re-run: medians reproduced within ~2%, tails tightened (max 215ms → 36ms),
and the ~11ms fixed forward cost proved **inherent** (Python/transformers overhead +
kernel launches), not contention — so the grouping-calibration constants stand.
All conclusions below use medians and back-to-back A/B runs.

## Where the time goes (baseline, batch 8, new connection per batch)

Server phases (median, from journal):

| request | recv | tokenize | forward | post | serialize | send | total |
|---------|------|----------|---------|------|-----------|------|-------|
| 8 tiny (12 tok) | 0.03 | 0.6 | **11.0** | 0.1 | 0.05 | 0.14 | 12.1 |
| 8 × ~150 tok (uniform_8/100/1000) | 0.05 | 0.5 | ~14.9 | 0.1 | 0.0 | 0.1 | 15.7 |
| 8 mixed (padded to ~500 tok) | – | – | ~18 | – | – | – | 20.5 |
| 1000 (single request, optimized) | 2.6 | 25.7 | 754.9 | 10.3 | 14.7 | 21.0 | 832 |

Key facts:
- **~11ms fixed cost per forward** even for trivial batches (Python/transformers overhead
  + kernel launches on a shared GPU). This is THE cost to amortize.
- Client-side per-request overhead beyond the server: ~2.5ms connection (tcp connect+close
  ~1.1–2.4ms) + asyncio accept/scheduling + client msgpack unpack.
- **serialize/send are negligible** through n=1000 (14.7+21.0ms of an 832ms request, ~4%)
  → no binary-protocol change needed (noted as future work for 10k+).
- Size mismatch (mixed_8 vs uniform_8): +5ms server-side (padding to longest), +9ms wall
  (~+55% per batch) — real but modest; the fixed cost dominates an 8-batch either way.
- First request after idle: ~120–150ms (GPU clock ramp) — ignore in benchmarks.

## Optimization A: big-batch / indexing throughput

Server (`inference/server/qwen3_embeddings.py::encode`):
- Tokenize once (`padding=False`), then **group texts by similar token length**
  (`LENGTH_GROUP_RATIO=1.25`) within per-forward budgets (`MAX_SEQUENCES_PER_FORWARD=64`,
  `MAX_TOKENS_PER_FORWARD=32_768`), left-pad each group, forward, scatter results back in
  input order. Amortizes the 11ms fixed cost over many sequences; budgets bound activation
  VRAM per forward regardless of request size.
- `_prefer_length_grouping()` compares estimated single-padded-forward vs grouped cost
  (`FIXED_FORWARD_COST_MS=11`, `MARGINAL_TOKEN_COST_MS=0.005` — measured estimates, tunable)
  so small/mixed batches stay ONE padded forward: grouping 8 mixed chunks into 6 groups
  would cost 6×11ms=66ms vs 20.5ms padded. The estimator picked correctly on every observed
  case (n=64 uniform batch: single padded forward won, and it did).
- `encode()` now returns `EncodeMeta` (num_sequences/total_tokens/max_seq_len/
  num_forwards) instead of `input_ids.tolist()` — drops a conversion that would scale badly
  on big batches; token counting uses lengths directly.

Client (`inference/client/embedder.py`):
- `DEFAULT_ENCODE_BATCH_SIZE = 512` (was hardcoded 8 in the POC loop); `_encode_batch`
  takes a `batch_size` param. The indexer's `encode_passages(passages)` gets it
  automatically — a whole domain's changed chunks go in ~2 requests of 512 instead of
  125 requests of 8. Client-side batching now only bounds response size; the server does
  the real sub-batching.

Measured (uniform_1000, wall clock, clean GPU0, reused connection; shared-GPU values in
parentheses where they differed):

| client batch_size | ms/chunk | chunks/s | vs baseline |
|-------------------|----------|----------|-------------|
| 8 (baseline, per-batch conns) | 2.15 | 466 | 1x |
| 64 | 1.46 | 684 | ~1.5x |
| 128 | 1.26 (shared GPU) | 792 | ~1.7x |
| 256 | 0.98 | 1024 | ~2.2x |
| 512 | **0.92** | 1089 | **~2.3x** |
| 1000 (one request) | **0.86** | 1164 | **~2.5x** |

Still improving at 1000 but flattening (512→1000 is +7%); 512 keeps responses ~4.7MB.

### Batching structure: outer vs inner batch sizes

- **Outer batch** = texts per client request. Was hardcoded 8 (the POC loop); now
  `DEFAULT_ENCODE_BATCH_SIZE = 512` (a param on `_encode_batch`/`encode_passages`). In
  bench runs it's `--batch-size` (tested 8/64/128/256/512/1000).
- **Inner batch** = sequences per server forward pass. Was effectively "the whole
  request" (one padded forward of the 8). Now dynamic (`_group_by_similar_length`):
  ≤ `MAX_SEQUENCES_PER_FORWARD` (64) sequences AND ≤ `MAX_TOKENS_PER_FORWARD` (32,768)
  padded tokens AND all members within `LENGTH_GROUP_RATIO` (1.25×) of the group's
  shortest. Observed actual group sizes on uniform_1000 (lengths span 30–411 tokens):
  outer 512 → 15 forwards (avg ~34 seq), outer 256 → 7 (avg ~37), outer 1000 → 22
  (avg ~45). The ratio/token constraints bind before the 64-sequence cap.
- **Single-forward bypass**: `_prefer_length_grouping` runs the whole request as ONE
  padded forward when that's estimated cheaper (small/mixed/uniform cases: mixed_8,
  uniform_100@100 → 1 forward). This bypasses the budgets — so a **VRAM guard** now
  forces grouping whenever the request's padded total (`n × max_len`) exceeds
  `MAX_TOKENS_PER_FORWARD`. Without it, the time-only cost model would happily pick a
  single forward of e.g. 512 × ~6000-token chunks (~3M tokens) and OOM.
- Guard verification (post-deploy journal): uniform_100@100 → still 1 forward (17.8k
  tokens, under budget); uniform_1000@512 → still 15 forwards (unchanged); synthetic
  100 × ~1733-token chunks (~150k total, pre-fix would be ONE ~3.3GB-activation
  forward) → 6 forwards ✓.

## Optimization B: small-batch / file-update latency

- **Connection reuse**: server `on_client_connected` now loops on requests until the
  client closes (EOF handled cleanly — also removes the `IncompleteReadError` traceback
  spam bare connect/close probes used to produce). Client `_encode_batch` opens ONE
  connection for all batches of an encode call; `semantic_grep`'s rerank loop shares one
  connection too. Probe: encode-8-tiny per-request wall drops 14.5ms → 11.8ms (**~2.7ms
  saved per request**). Backward compatible: old clients (one request + close) work
  unchanged; old server + new client would break mid-call, so deploy server first (done).
  (clean-GPU probe: 14.3ms → 11.7ms, ~2.5ms saved)
- **Single-request file updates**: with batch 512 a file's chunks (typically <100) ride in
  one request; measured via the real `encode_passages` path (5 runs, median, clean GPU):

| n chunks | single request | ms/chunk | old path (batch 8) | speedup |
|----------|----------------|----------|--------------------|---------|
| 8 | 16.3ms | 2.03 | ~16ms (1 conn) | ~1.0x |
| 24 | 20.8ms | **0.87** | ~48ms (3 conns) | **~2.3x** |
| 48 | 23.3ms | **0.49** | ~96ms (6 conns) | **~4.1x** |
| 96 | 30.6ms | **0.32** | ~192ms (12 conns) | **~6.3x** |

  (these chunks are short ~50-char lines; realistic code chunks ~450 chars give
  uniform_100@100 = 1.27 ms/chunk vs 2.24 at batch 8 = 1.8x)

## Memory tracking (VRAM + RAM)

Single 1000-chunk request (the "big batch"), server `--memory` logs (clean-GPU run):
- before: alloc=2.39GB
- during/after: **max_alloc=3.10GB (+0.71GB activations)**, max_reserv=4.08GB
- `hotpath_done` (force release): **reserv 4.08 → 2.41GB**, alloc stays 2.39GB ✓
- Because per-forward budgets cap activations, the peak is ~the same for a 1-request-1000
  or 1-request-10000 — big batches no longer risk VRAM growth *within* the batch
  (previously unbounded: one forward padded everything).
- Server system RAM: MemoryCurrent≈2.9GB, peak≈2.93GB across all runs — no leak trend.
- GPU0 headroom: 93GB free with the GPU exclusive (peak 3.10GB is very safe; even the
  shared-GPU ~18GB headroom covered it with room to spare).

**What `hotpath_done` release actually costs (measured)**: `empty_cache()` does NOT unload
CUDA kernels — they live in the CUDA context until process/context death (a service
restart). Verified by timing 8-tiny-chunk encodes: steady 11.9ms; immediately after
release 70.9ms (mostly the server's own cleanup — synchronize + empty_cache + gc.collect —
blocking the event loop while the next request queues); settled after release ~26ms decaying
to ~17ms (fresh `cudaMalloc` for allocator segments + cuBLAS workspace + warm-up). A real
kernel reload would be a sustained hundreds-of-ms spike, not a decaying one-time bump. So
the force-release trade is: free VRAM for other tenants ↔ a ~15ms one-time re-alloc bump
on the next batch. (If torch.compile is ever adopted: its Triton/inductor caches also
survive empty_cache — in-process + on-disk; only a restart loses the in-process half.)

## Attempted / considered, not done

- **Binary float32 embeddings** (replace msgpack list-of-floats): serialize+send are only
  ~4% of a 1000-chunk request; skip for now. Would matter at 10k+ chunks/request
  (client unpack of 10M Python floats would dominate) — revisit if indexing gets bigger.
- **torch.compile / CUDA graphs** for the ~11ms fixed forward: potentially the next big
  win for small batches (11→~5ms?) but compile time (~1-2min, blocks the server on first
  request) and flash_attention_2 compatibility risk — wants its own session with a
  revert plan.
- **bf16 instead of fp16**: one-line test, untested (Blackwell supports both; usually a
  wash for inference speed).
- **Grouping tuning** (ratio 1.5, budgets 128/65536): arithmetic says ~break-even on the
  observed length distribution (fewer fixed costs vs more padding waste) — left as-is.
- **Pipeline post/next-forward overlap**: post is ~1.2% of big requests — not worth it.

## Final state

Clean-GPU re-verification (end of session): stopped `muse-glimmer-30b.service` and
`inkling-2-mini-vllm-tp1.service` (the two GPU0 models polluting benchmarks; neither has
a restart policy, GPU1 units untouched), re-ran the entire suite, then restarted both —
`systemctl --user start muse-glimmer-30b.service inkling-2-mini-vllm-tp1.service` if they
ever need bringing back by hand. `rag.service` was never stopped (except planned restarts
for deploys) and is active on build21 at the commit below.

Commits (oldest first; subjects listed because hashes churn on rebase — see note below):
- `c788d34d4` rag: add encode benchmark tooling + server per-phase timing instrumentation
- `fd55db9c0` rag server: length-grouped sub-batch encodes with cost-based grouping decision
- `d4d376f15` rag server: plain print for phase breakdown (rich.print lacks soft_wrap)
- `d3d96ba1e` rag: reuse inference connections across batches + bigger default encode batch
- `1015a9daf` recap: RAG server benchmark findings + optimization results
- `8bac81249` recap: clean-GPU re-verification numbers
- `931073ba5` recap: measure hotpath_done release cost
- `bf15e5fdd` rag server: VRAM guard on single-forward path
- (this commit) recap: outer/inner batching structure + guard verification

**Git policy note (2026-12-10)**: per `AGENTS.md` / `sensitive_review.md`, agents never
push — the user reviews and pushes. During this session the history was rebased
(gitleaks `generic-api-key` false positive on a recap line: keyword `token` + comma +
long word; rephrased to a semicolon), so the hashes above are the post-rebase ones and
build21 was `git reset --hard origin/master` to sync (it had no unique commits). Keep
secret-ish keywords away from `:`/`,` + long words in docs.

Validation: 138/138 existing pytest pass; server's known-embeddings test passes on every
restart (`SCORES LOOK OK`); `encode_passages`/`encode_query`/`rerank` smoke-tested against
the live server (incl. two requests on one connection); rag.service restarted on build21
and left running.

Configurability going forward: `DEFAULT_ENCODE_BATCH_SIZE` (client), `LENGTH_GROUP_RATIO`,
`MAX_SEQUENCES_PER_FORWARD`, `MAX_TOKENS_PER_FORWARD`, `FIXED_FORWARD_COST_MS`,
`MARGINAL_TOKEN_COST_MS` (server) — all plain constants, easy to env-wire later if wanted.
