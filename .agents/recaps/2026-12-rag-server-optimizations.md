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

## Findings

(to be filled in as benchmarks run)

## Optimization attempts

(to be filled in)
