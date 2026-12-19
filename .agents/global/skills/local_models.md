---
description: OpenAI-compatible /v1/chat/completions contract for local servers (vLLM, llama-server, SGLang) — streaming SSE lifecycle, non-streaming schema, metrics, and the LangChain clients (ChatOpenAICompatible) that consume them
---

# Local model servers: chat completions foundations

Reference for agents writing or reviewing a harness (request builder, SSE
parser, response accumulator, metrics collector, LangChain client) against
local OpenAI-compatible servers: **vLLM**, **llama-server** (llama.cpp),
**SGLang** and **Muse Inference**.

Provenance markers used below:
- **(official)** — verified against upstream docs/source (see Sources).
- **(local ext)** — NOT upstream; a deployment-specific patch in Wes's
  environment. Never assume a peer deployment has it.

Core rules every harness must honor:

- Never assume a field is absent means "zero/empty": JSON `null` and missing
  keys both occur and mean *unknown*, not 0 or "".
- Never assume chunk shape is uniform: usage/metrics chunks may have an
  **empty `choices` array** (or no `delta`), interleaved with content chunks.
- Accumulate by key (`delta.content` concatenation; tool calls matched on
  `tool_calls[].index`), never by chunk order alone.
- **Do not assume the position of stats** (usage/timings/metrics) relative to
  the finish event — it varies by backend and by request flags. Check and
  react when found. (Hard-won lesson, see ChatLlamaServer notes below.)

---

## 1. Streaming (`"stream": true`)

### Request

```
POST /v1/chat/completions
Content-Type: application/json
Accept: text/event-stream

{ "model": ..., "messages": [...], "stream": true, ... }
```

Backend-specific request flags (metrics etc.) are listed in "Requesting
metrics" below — send only what the target backend supports.

### SSE framing

- Body is a sequence of SSE events: `data: {json}\n\n` lines. Multiple `data:`
  lines in one event are concatenated with `\n`.
- Events may be **comment lines** (`:` prefix) used as keep-alive pings
  (llama-server sends these at `--sse-ping-interval`, default 30s) — skip them.
- Stream ends with the literal sentinel line `data: [DONE]` (not JSON — the
  parser must special-case it).
- Each JSON payload is one **chunk** of schema `object: "chat.completion.chunk"`
  with fields: `id`, `object`, `created`, `model`, `choices[]`, plus
  `system_fingerprint`. Chunks may additionally carry `usage`, `metrics`,
  `timings`, `sglext`, `__verbose` depending on backend/flags.

### Chunk lifecycle: first → last

| Phase | What it contains |
|---|---|
| **First chunk** | `choices[0].delta.role = "assistant"`. `content` is often **`null`** here (it's announcing the role, not text — observed on llama-server). Do not treat `null` content as an error. |
| **Early (reasoning models)** | Reasoning/thinking deltas **before** any visible content. Field name varies: llama-server `delta.reasoning_content` **(official)**; vLLM `delta.reasoning` **(official)**; SGLang follows the model/template (normalize both names). Some backends omit `content` entirely during this phase. |
| **Middle** | `delta.content` fragments — arbitrary token boundaries; a "word" may arrive as several chunks and a chunk may hold multiple tokens. Never assume chunk == word. |
| **Tool calls (if any)** | First tool delta carries `id`, `type: "function"`, `index`, `function.name`. **Subsequent deltas for the same tool call carry only `index` + `function.arguments` fragments** (JSON built up incrementally — only valid JSON once the last fragment arrives). Multiple parallel tool calls are distinguished **only by `index`**; accumulate each independently. vLLM omits `tool_calls` entirely when empty (official serializer behavior). |
| **Finish event** | The choice gets `finish_reason` (`"stop"`, `"length"`, `"tool_calls"`, ...). The `delta` is typically empty `{}` or `content: ""`. **Irregularity:** vLLM can deliver the final text delta on the finish event itself — never assume the last text delta precedes the finish event by one. Ordinary chunks carry `finish_reason: null` (JSON null) meaning "not finished yet", not an error. |
| **Tail chunk(s)** | Metrics/usage — may have **empty `choices`**. How many and what's in them varies per backend (below). Then `data: [DONE]`. |

Completion detection: mark "done" on `finish_reason` set, **or** usage/metrics
observed, **or** `[DONE]` — never require all three. On these backends the
finish event always arrives before the stats tail (when stats are requested).

### Backend irregularities (streaming)

**vLLM** **(official unless noted)**
- Reasoning field is `delta.reasoning` (not `reasoning_content`).
- `system_fingerprint` is set **only on the final chunk** (schema comment:
  "Set only on the final chunk of a stream") — a harness reading fingerprint
  from the first chunk will miss it.
- Extra vLLM fields: `choices[].stop_reason`, `choices[].token_ids`,
  top-level `prompt_token_ids`, `prompt_text` (first chunk only, when
  `return_prompt_text: true`), `weight_versions` (final chunk).
- `metrics` object (see Requesting metrics) on the final chunk; the final
  text may share the finish event (observed, live test).
- With `stream_options.continuous_usage_stats`, usage rides on every chunk.
- `system_fingerprint` nuance: stamped on the finish chunk when
  include_usage is off; the usage chunk overrides it as the true final
  message when on — never on content chunks.
- Backend detection: `system_fingerprint` starts with `vllm-`; response
  header `x-inference-backend: vllm` on Wes's deployments **(local ext)**.

vLLM tail ordering **(official, verified in serving code + docs)**:

```
... content/reasoning deltas ...
[finish chunk: choices[0].finish_reason set; MAY carry the final text delta]
[usage chunk: choices=[], usage + metrics on the SAME SSE, + fingerprint]
data: [DONE]
```

- **`usage` and `metrics` ride the SAME final chunk** — not separate SSEs
  (separate metadata SSEs are SGLang's pattern; don't confuse them).
- That usage chunk is **only emitted when usage reporting is on**
  (`stream_options.include_usage: true` or server `--enable-force-include-usage`)
  — so without include_usage you get **no metrics at all**, even with the
  server metrics flag enabled.
- `--enable-force-include-usage` forces usage AND enables continuous usage
  stats (usage on every chunk).

**SGLang** **(official unless noted)**
- Sends up to **two separate metadata chunks** at the end: an `sglext`
  speculative/cached-details chunk (empty choices), then a `usage` chunk.
  Observed order: last text → finish → `sglext` chunk → usage(+timings) chunk.
  Merge without letting later null placeholders erase earlier stats.
- `usage.reasoning_tokens` is a **flat** field on `usage` AND
  `completion_tokens_details.reasoning_tokens` is always set (0 = no
  reasoning) — both official.
- Choices carry SGLang-specific `matched_stop` (stop string/token that ended
  generation) — also usable for backend detection.
- `stream_options.continuous_usage_stats` and `include_internal_content`
  (Kimi-K3 token ids per increment) are official extensions.
- Cache reporting (`prompt_tokens_details.cached_tokens`) additionally
  requires the server launch flag `--enable-cache-report`; absent counts are
  unknown, not zero.
- `timings.choices[]` overlay + `return_timings` request flag: **(local ext)**
  — NOT in upstream SGLang; it is a timing patch in Wes's deployment. Fields
  observed: `index`, `prompt_tokens`, `completion_tokens`, `cached_tokens`,
  `first_token_latency` (s), `e2e_latency` (s), `queue_time` (s),
  `decode_throughput` (tok/s), `forward_entry_time`, `prefill_finished_time`,
  and spec-decoding counts. Guard all uses of this.
- Backend detection: `sglext` present, or `timings.choices` present, or a
  choice with `matched_stop`; header `x-inference-backend: sglang`
  **(local ext)**.

**llama-server** **(official unless noted)**
- `timings` object is **documented on `/v1/chat/completions` responses** —
  no flag required. It rides on exactly one chunk: the finish chunk when
  usage is not requested, or a trailing usage-only chunk (empty `choices`)
  when it is. (README documents timings; chunk placement observed in live
  tests.)
- With the `verbose: true` request param **(official, llama.cpp PR #24864)**
  the response also includes `__verbose` (full generation-settings dump) and
  the raw `prompt`.
- `usage` object is standard OpenAI shape, incl. `prompt_tokens_details.cached_tokens`.
- Reasoning via `delta.reasoning_content` (Deepseek-style, official);
  controlled by `--reasoning-format` / per-request `reasoning_format`
  (`none` leaves thoughts unparsed in content).
- `system_fingerprint` matches `b<number>-<hex>` (e.g. `b12230-a4d4f2fd4`);
  HTTP response header `Server: llama.cpp`.
- Keep-alive comment pings during long prompt processing
  (`sse_ping_interval`, per-request override) — parser must skip `:` lines.
- Extra request params of note: `chat_template_kwargs`
  (e.g. `{"enable_thinking": false}`), `reasoning_effort`, `reasoning_control`
  (early-stop via `/v1/chat/completions/control`), `parallel_tool_calls`.
- The raw (non-OAI) `/completion` endpoint is a different world (per-token
  `content`/`tokens`/`stop`, `timings_per_token`, `response_fields`,
  `return_progress`) — out of scope for this contract.

### Requesting metrics (streaming)

| Flag | Backend | Effect |
|---|---|---|
| `stream_options: { include_usage: true }` | all three **(official)** | `usage` on tail chunk (vLLM: empty-choices chunk; llama-server: may merge onto finish chunk) |
| `stream_options: { continuous_usage_stats: true }` | vLLM, SGLang **(official)** | usage on every chunk (cumulative snapshots) |
| server `--enable-per-request-metrics` | vLLM **(official)** | required server-side for `metrics` (default off); conflicts with `--disable-log-stats`; docs: `docs/features/per_request_metrics.md` |
| server `--enable-force-include-usage` | vLLM **(official)** | force usage on every request (+ continuous usage stats) |
| server `--enable-prompt-tokens-details` | vLLM **(official)** | gates `usage.prompt_tokens_details` (cached_tokens); default off |
| server `--per-request-spec-decode-metrics {none,summary,detailed}` | vLLM **(official)** | gates `metrics.speculative_decoding` (default `none`); only meaningful with spec-dec enabled |
| `return_spec_tokens_details: true` | SGLang **(official)** | `sglext.spec_tokens_details` |
| `return_cached_tokens_details: true` | SGLang **(official)** | `sglext.cached_tokens_details` (server also needs `--enable-cache-report` for usage cache counts) |
| `return_input_ids_in_sglext` / `return_output_ids_in_sglext` | SGLang **(official)** | token ids in `sglext` (also via `x-sglext-return-*-ids: 1` headers) |
| `return_timings: true` | SGLang **(local ext)** | `timings.choices[]` overlay on tail chunk |
| `verbose: true` | llama-server **(official, PR #24864)** | `__verbose` settings dump + raw prompt (timings need no flag) |

Unknown request flags are usually ignored, but a harness should only send
flags its target backend supports (detect via `/v1/models` or config).

### Interpreting the metrics

**`usage` (OpenAI-compatible, all backends when requested):**

| Field | Meaning |
|---|---|
| `prompt_tokens` | **Total** input tokens **including cached** |
| `prompt_tokens_details.cached_tokens` | input served from prefix cache; *new* input = `prompt_tokens - cached_tokens` |
| `completion_tokens` | generated tokens **including reasoning** |
| `reasoning_tokens` | reasoning subset — OpenAI location `completion_tokens_details.reasoning_tokens`; SGLang also flat on `usage` |
| `total_tokens` | `prompt_tokens + completion_tokens` |

Final output tokens = `completion_tokens - reasoning_tokens` (unknown when the
reasoning split is absent or inconsistent, e.g. reasoning > output).

**vLLM `metrics` (`PerRequestMetrics`, official; needs
`--enable-per-request-metrics` + usage reporting on):**

Timestamp chain: `queued → scheduled → first_token → last_token`. Each field
is `null` when its timestamps are unavailable; **all suppressed for `n > 1`**
(timing describes one sequence, can't be attributed to the request — token
usage stays accurate).

| Field | Meaning |
|---|---|
| `time_to_first_token_ms` | scheduled → first output token (excludes queue wait; includes prefill) |
| `time_to_first_content_token_ms` | scheduled → first non-empty **text** (excludes reasoning/tool output); streaming only; can exceed TTFT for reasoning models; null non-streaming |
| `generation_time_ms` | first → last output token (pure decode; excludes queue + prefill) |
| `queue_time_ms` | queued → scheduled (scheduler wait) |
| `mean_itl_ms` | mean inter-token latency = decode_time / (n_tokens − 1); null for single-token |
| `tokens_per_second` | ALL generated tokens over scheduled → last token (**includes prefill** — not the reciprocal of mean_itl_ms) |
| `speculative_decoding` | needs `--per-request-spec-decode-metrics`: `summary` = mean_acceptance_length, draft_acceptance_rate, histograms; `detailed` adds per-step arrays; only for `n == 1` |

Note: `usage.prompt_tokens_details.cached_tokens` additionally needs
`--enable-prompt-tokens-details` (default off) — absent cache counts are
unknown, not zero.

**llama-server `timings` (official):**

| Field | Meaning |
|---|---|
| `prompt_n` | **new** prompt tokens being processed (excludes `cache_n`) |
| `cache_n` | prompt tokens reused from cache |
| `predicted_n` | generated tokens |
| `prompt_ms` / `predicted_ms` | prefill / decode phase wall-clock durations |
| `prompt_per_token_ms` / `predicted_per_token_ms` | per-token phase costs |
| `prompt_per_second` / `predicted_per_second` | phase throughput |

Total context tokens = `prompt_n + cache_n + predicted_n` (README).
Speculative decoding counters (`draft_n`, `draft_n_accepted`) also appear when
spec-dec is enabled.

**SGLang `sglext.spec_tokens_details` (official):**

| Field | Meaning |
|---|---|
| `spec_num_proposed_drafts` / `spec_num_correct_drafts` | drafts proposed / accepted |
| `spec_accept_rate` | acceptance rate (0..1) |
| `spec_accept_length` | mean accepted run length |
| `spec_verify_ct`, `spec_cap_length`, `spec_block_accept_length` | verify steps, cap lengths |
| `spec_correct_drafts_histogram`, `spec_cap_lens_histogram` | distributions |

---

## 2. Non-streaming (`"stream": false` or omitted)

### Request / response schema

```
POST /v1/chat/completions
{ "model": ..., "messages": [...], "stream": false }
```

Single JSON response, `object: "chat.completion"`:

```json
{
  "id": "chatcmpl-...",
  "object": "chat.completion",
  "created": 1700000000,
  "model": "...",
  "system_fingerprint": "...",
  "choices": [
    {
      "index": 0,
      "message": {
        "role": "assistant",
        "content": "full text",
        "reasoning_content": "...",
        "reasoning": "...",
        "tool_calls": [ { "id": "...", "type": "function",
                          "index": 0,
                          "function": { "name": "...", "arguments": "{...}" } } ]
      },
      "finish_reason": "stop",
      "logprobs": null
    }
  ],
  "usage": { "prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0,
             "prompt_tokens_details": { "cached_tokens": 0 },
             "completion_tokens_details": { "reasoning_tokens": 0 } }
}
```

Key differences from streaming: the whole message is in `choices[].message`
(not `delta`), `finish_reason` is always final in the single response, and
`tool_calls[].function.arguments` is complete JSON (no incremental fragments).

### Backend irregularities (non-streaming)

- **Reasoning field name** varies as in streaming (`reasoning` vs
  `reasoning_content`). Normalize: prefer `reasoning_content`, fall back to
  `reasoning` (this is the precedence used by both LangChain clients).
- **`usage`**: vLLM and SGLang include it by default. llama-server includes
  standard `usage` (official).
- **Backend extras ride the same top level**: llama-server `timings`
  (official) and `__verbose` (with `verbose: true`); vLLM `metrics`
  (with `--enable-per-request-metrics`); SGLang `sglext` (with the
  `return_*_details` flags). A non-streaming harness should preserve these
  verbatim alongside parsed stats.
- `content` may be `null` when the model only produced reasoning/tool calls.
- Multi-choice (`n > 1`) is rarely used by these servers; still index by
  `choices[].index`, never by array position. vLLM's spec-decoding metrics
  are null for `n > 1`.

### Requesting metrics (non-streaming)

- `usage` needs no special flag on any of the three for chat completions.
- vLLM `metrics`: server flag `--enable-per-request-metrics` (no per-request
  opt-in); also exposed via Prometheus `/metrics` endpoint separately.
- SGLang: `return_cached_tokens_details` / `return_spec_tokens_details` apply
  to request bodies generally; `return_timings` overlay is
  streaming/deployment-specific **(local ext)**.
- llama-server: `timings` is in the response by default; add `verbose: true`
  for `__verbose`.

---

## 3. LangChain clients (`langchain-llama-server` repo)

Wes's clients for exactly these backends, in
`~/repos/github/g0t4/langchain-llama-server`. Use them (or mirror their
behavior) instead of raw `ChatOpenAI` when backend extras matter.

### Start with Clanker Mode for a working Python harness

The most complete example is
`~/repos/github/g0t4/dotfiles/tools/clanker_mode/clanker_stream.py`.
Follow `StreamingRound.invoke` and `ainvoke` for tool-bound models, throttled
`stream.preview()` updates, strict final tool validation and interrupted streams.
Follow `clanker_mode.py` → `wes.ai.session.Session.record_round` for writing
a `model_round` with the completion and stats snapshot. Check `stream_test.py` and `clanker_mode_test.py` for late usage and
split tool arguments.

Use `capture_completion(bound.stream(messages))` or
`acapture_completion(bound.astream(messages))` from `langchain_openai_compatible`
for any LangChain chat model. Iterate the stream for normal chunks or iterate
`stream.events()` for `ChunkEvent` objects with `.chunk` and `.raw_chunks`,
followed by one local `AccumulatedCompletion` on natural exhaustion.
Always drain past `finish_reason` to capture trailing diagnostics. Use
`completion.message` and `completion.stats` instead of merging chunks or
scanning for backend fields in each application. For a plain `AIMessage`,
call `calculate_stats(message)`. Providers that drop raw events can still
supply LangChain usage. After an interruption use `stream.get_trace().stats`
for partial reports.

For a new Python trace, use `JsonlTrace(directory)` from
`langchain_openai_compatible` or reuse the existing app writer. Call
`trace.event("model_round", **model_trace_fields(source))` with a captured
completion, interrupted trace, or plain invoke result. LangGraph already
merges progress chunks into `on_chat_model_end` output. See
`mcp-servers/src/agents/subagents/delegate.py` for that path. Full traces
can contain sensitive content and headers. Use
`model_trace_fields(source, include_completion=False)` for stats alone.

### `ChatOpenAICompatible` — the current client

`langchain_openai_compatible.chat_models.ChatOpenAICompatible`, a
`BaseChatOpenAI` subclass. Design goals: keep the **raw server chunks** while
getting LangChain's projection, normalize reasoning, and preserve metrics
verbatim.

What it does:

- **Raw payload preservation**: every server event is deep-copied into
  `message.response_metadata["raw_chunks"]` (a one-element list per chunk;
  LangChain concatenates lists when chunks are added, so merging preserves
  order). Non-streaming: the whole payload in
  `response_metadata["raw_response"]`. `model_provider: "openai_compatible"`.
- **Reasoning normalization**: `reasoning_content` preferred, `reasoning` as
  fallback → `message.additional_kwargs["reasoning_content"]`, from
  `choices[0].delta` (stream) or `choices[0].message` (non-stream).
- **Backend inference** → `response_metadata["backend"]`, labeled **once**
  on the first identifiable event (LangChain concatenates string metadata on
  add, so emitting it repeatedly would corrupt merges). Precedence:
  1. `x-inference-backend` response header (deployment-declared) **(local ext)**
  2. Top-level `backend` when supplied, otherwise `Server: llama.cpp` → `llama-server`
  3. `system_fingerprint` startswith `vllm-` → `vllm`;
     matches `b[0-9]+-[0-9a-f]+` → `llama-server`
  4. `sglext` present, or `timings` with `choices` → `sglang`
  5. `timings` dict (no `choices`) → `llama-server`
  6. `usage` + `metrics` dicts → `vllm`
  7. any choice with `matched_stop` → `sglang`
  Server-reported model id (may differ from the configured alias) →
  `response_metadata["model"]`.
- **Response headers** (`include_response_headers=True` default): captured in
  `response_metadata["headers"]` on the first stream chunk / completed
  response; disable for payload-only inference.
- **Stream capture**: `stream_completion(...)` / `astream_completion(...)`
  are context managers yielding a `CompletionStream` / `AsyncCompletionStream`
  that wraps the LangChain stream:
  - keeps `raw_chunks` in order, plus **client-side timing** (`ClientTiming`:
    `started_at`, `ended_at`, `elapsed_ms`, per-event `event_offsets_ms`,
    `first_reasoning_ms`, `first_answer_ms`, `first_event_ms`) — wall-clock
    truth independent of backend stats;
  - `get_trace()` → `AccumulatedCompletion` (naturally exhausted) **or**
    `InterruptedCompletion` (`outcome: "cancelled" | "error"`, with
    `backend`, `model`, `headers`, `error_type`, `error_message`) — works when
    the stream is closed early (user interrupt, error, early exit from the
    `with` block);
  - `get_final_completion()` requires natural exhaustion (raises otherwise);
  - merge semantics: usage reports on these backends are **cumulative
    snapshots** → the merged message takes the **last** non-None
    `usage_metadata` and clears per-chunk ones; tool calls are reassembled
    with exact arguments, sorted by `index`, into
    `additional_kwargs["tool_calls"]`.
- **Backend-specific request flags are the caller's responsibility** via
  `extra_body`, e.g. llama-server `{"verbose": true}`, SGLang
  `{"return_spec_tokens_details": true, "return_cached_tokens_details": true,
  "return_timings": true}` (local ext), and
  `{"chat_template_kwargs": {"enable_thinking": false}}` to disable thinking.

### `calculate_stats(source)` — standardized stats

`langchain_openai_compatible.stats.calculate_stats` accepts an
`AccumulatedCompletion`, `InterruptedCompletion`, or plain `AIMessage` and
reads the **latest report of each kind** (`usage`, `metrics`, `sglext`,
`timings`) across the raw chunks:

- `usage` is **request-wide**; per-choice diagnostics are only combined with
  it when there is a **single choice** — with multiple choices the per-choice
  reports are discarded (never attribute one choice's spec counters to the
  request).
- Backend timing mapping:
  - **sglang** (`timings.choices[0]` and/or `sglext.spec_tokens_details`):
    `decode_throughput` → output tok/s; `first_token_latency`/`queue_time`
    (seconds → ms) → `time_to_first_token_ms`/`queue_ms`; input tok/s =
    `(tokens - cached) / (prefill_finished_time - forward_entry_time)`;
    spec counts merged from choice + `sglext`.
  - **vllm** (`metrics`): `time_to_first_token_ms`, `queue_time_ms`,
    output tok/s = `1000 / mean_itl_ms`; spec from `metrics.speculative_decoding`
    (`num_draft_tokens`, `num_accepted_draft_tokens`, `draft_acceptance_rate`,
    `mean_acceptance_length`).
  - **muse-inference** (local ext) uses the same flat timings as llama-server.
    Preserve the declared backend. The Neovim accumulator intentionally matches
    the flat timings branch to set `done` and `finished_at` even when the first
    chunk already supplied `backend`.
  - **llama-server** (`timings`): `cache_n`, `prompt_n` (total input =
    `prompt_n + cache_n` when usage absent), `predicted_n`,
    `prompt_per_second`, `predicted_per_second`, `draft_n`/`draft_n_accepted`.
- Output `CompletionStats` includes `backend`, `total_tokens`,
  `input.{tokens, cached_tokens, uncached_tokens, prefill_ms, tokens_per_second, estimated_tokens_per_second}`,
  `output.{decode_ms, mean_itl_ms, overall_tokens_per_second}`,
  `output.{tokens, reasoning_tokens, non_reasoning_tokens, tokens_per_second,
  draft.{drafted_tokens, accepted_tokens, acceptance_rate, mean_accept_length}}`,
  `time_to_first_token_ms`, `queue_ms`. Draft acceptance rate is computed as
  accepted/drafted when not reported (and accepted ≤ drafted).

### Neovim completion stats

For Lua frontends, use `completion:stats()` inside
`on_curl_exited_successfully(completion)`. The transport supplies the accumulated
completion after draining the stream. A request with no SSE can have no
completion, and a completion without usable reports returns nil for stats.
Chunks are for progress. A single chunk can contain many tokens.

`lua/ask-openai/backends/completion_stats.lua` mirrors the Python fields above.
For saved metadata call its `calculate(metadata)` directly. Keep formatting in
`status/completion_stats.lua` and preserve original reports in traces.
Use `≈` for TTFT-based input estimates. For Python trace loaders, pass projected
reports directly to `langchain_openai_compatible.calculate_report_stats(report)`.

### `ChatLlamaServer` — legacy client (llama-server only)

`langchain_llama_server.chat_models.ChatLlamaServer` — kept for reference;
`ChatOpenAICompatible` supersedes it. Still worth knowing:

- Exposes llama-server extras as `message.debug = DebugInfo(timings, __verbose)`
  (only set when present; consumers must `hasattr(message, "debug")`).
- Self-reports the true final chunk via `chunk_position = "last"` on whichever
  chunk carries `timings` (or usage) — llama-server attaches `timings` to
  exactly one chunk, whether that's the finish chunk (`stream_usage=False`)
  or a trailing usage-only chunk with empty `choices` (`stream_usage=True`).
  This prevents LangChain from appending its own empty end-marker chunk.
- Documented lesson: *"DO NOT ASSUME the position of debug (timings) / usage
  in terms of all chunks, just check and react when found."*
- Note `api_key=""` is required (not None/unset) with `BaseChatOpenAI`.

---

## Harness checklist

When writing or reviewing a harness, verify each of these; fix what's missing:

1. **SSE parsing**: splits on `data:` lines, concatenates multi-line `data`
   fields, skips comment/keep-alive lines (`:` prefix), handles the `[DONE]`
   sentinel, tolerates frames split across reads (buffer until blank line).
2. **Null-safety**: `content: null`, `finish_reason: null`, missing `delta`,
   missing `choices` — treated as "nothing here", never crashes, never
   coerced to 0/"" silently in stats.
3. **Empty-choices chunks**: usage/metrics chunks with `choices: []` captured
   for stats, not discarded as noise, not misattributed to a choice.
4. **Accumulation**: content concatenated in order; tool calls keyed by
   `index` (id/name from first delta, arguments appended); finish_reason
   captured from whichever event sets it; final text allowed on the finish
   event (vLLM).
5. **Reasoning normalization**: `reasoning` (vLLM) and `reasoning_content`
   (llama-server/others) mapped to one internal field
   (prefer `reasoning_content`, fall back to `reasoning`).
6. **Metrics request**: correct opt-in flags per backend
   (`stream_options.include_usage` baseline; vLLM server flag for `metrics`;
   SGLang `return_*_details`; llama-server `verbose` for `__verbose`);
   backend detected before sending backend-specific flags; local-ext features
   (`return_timings`, `x-inference-backend`) guarded.
7. **Metrics capture**: usage merged from tail chunk(s); last cumulative
   snapshot wins; later null placeholders don't erase earlier values; raw
   objects (`usage`/`metrics`/`timings`/`sglext`/`__verbose`) preserved
   verbatim alongside parsed stats; per-choice diagnostics not combined with
   request-wide usage when `n > 1`.
8. **Completion detection**: request complete when `finish_reason` set **or**
   usage/metrics observed **or** `[DONE]` — never require all three.
9. **Interruption**: cancelled/errored streams still yield the chunks
   received so far (with client-side timing), not just a raised exception.
10. **Error signal**: an `error` field on a chunk (or HTTP error mid-stream)
    surfaces as an error, not as content.

---

## Sources

Verified against upstream (2026-12):

- llama.cpp server README (`/v1/chat/completions`: timings, usage,
  reasoning_content, chat_template_kwargs, sse pings):
  https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md
- llama.cpp `verbose` request param: https://github.com/ggml-org/llama.cpp/pull/24864
- vLLM protocol/serving (`DeltaMessage.reasoning`, `PerRequestMetrics`,
  `ChatCompletionStreamResponse`, `should_include_usage`):
  `vllm/entrypoints/openai/chat_completion/{protocol,serving}.py`,
  `vllm/entrypoints/generate/base/protocol.py`,
  `vllm/entrypoints/serve/utils/api_utils.py` on `vllm-project/vllm@main`
- SGLang protocol (`SglExt`, `SpecTokensDetails`, `UsageInfo`,
  `StreamOptions`, `matched_stop`, `return_*_details` flags):
  `python/sglang/srt/entrypoints/openai/protocol.py` on `sgl-project/sglang@main`
  (NOTE: `return_timings`/`timings.choices` absent upstream → local ext)
- OpenAI streaming baseline (`stream_options.include_usage`, `[DONE]`):
  https://platform.openai.com/docs/api-reference/chat/streaming

Repo evidence (observed behavior, live tests & fixtures):

- `langchain-llama-server`: `langchain_openai_compatible/{chat_models,completion,stats}.py`,
  `tests/live/test_stream_usage.py` (per-backend SSE tails),
  `langchain_llama_server/tests/integration_tests/test_stream_usage.py`
  (llama-server timings placement), `fixtures` in
  `ask-openai.nvim/tools/chat_viewer/fixtures/sglang-sse-timings.json`
- `ask-openai.nvim`: `lua/ask-openai/agents/models/params.lua` (request flag
  builder), `lua/ask-openai/backends/openai_schema.lua` (schema annotations),
  `tools/chat_viewer/METRICS.md` + `timings.py` (metrics interpretation)
