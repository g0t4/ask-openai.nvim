# Backend statistics

The summary tables use this order: cached tokens, newly processed input,
reasoning/final split where reported, generated output, speculative decoding,
and phase durations. `#1` is the first assistant message, regardless of how many
user/tool messages precede it. Headers can wrap. There are no speed bars.

- llama-server `prompt_n` is **new input**, excluding `cache_n`.
- OpenAI-compatible `usage.prompt_tokens` includes cached tokens. New input is
  `prompt_tokens - prompt_tokens_details.cached_tokens`. An absent cache count
  is unknown, not zero. The per-message display labels inclusive input when
  that is all the server supplied; the summary's new-input cell stays unknown.
- Output includes reasoning. Final output is `completion_tokens - reasoning_tokens`.
  Thinking percentage is reasoning divided by output. The split stays unknown
  when the reasoning count is absent or inconsistent (for example, greater than
  total output). Raw counters are still preserved and visible in message stats.
- vLLM's approximate input rate uses new input / scheduled-to-first-token time.
  Approximate decode rate uses `(output - 1) / first-to-last-token time`.
  These are effective wall-clock phase rates, marked `≈`.
- Durations are seconds with two decimal places. The totals sum new input,
  generated output and phase durations; they do not sum cumulative cached counts
  or average speeds. Thinking percentage in the total row uses aggregate counts.
  Phase totals omit tool execution and other agent overhead.
- Cache continuity uses the previous **total input + generated output** as the
  expected next cached count for each backend, with the existing one-token
  tolerance. This is a continuity heuristic: template changes, discarded reasoning,
  cache-block boundaries and eviction can all produce a `MISS` indication.

## Read vs write (below the table)

Five lines follow each summary table:

1. `total_tokens` — the running total: the **last** turn's context size
   (full prompt including cached tokens + predicted; for llama-server that is
   `prompt_n + cache_n`, since its `prompt_n` excludes the cache). Every turn's
   prompt re-counts all prior context, so
   totals are never summed across turns. Shown only here (and in the
   experimental `total` column at the right edge of the `--all` table); never
   in the normal table, where cached + new input already account for the
   prompt. The `total` column has no totals-row value for the same reason.
2. `write_tokens` — everything the model emitted (content + reasoning + tool
   calls), summed across all assistant messages. Output is additive, not a
   running total.
3. `read_tokens` — derived: the last turn's context minus all output, i.e.
   everything in the final context the model did not write itself (system/
   developer + user + tool outputs). Summing per-turn prompts would instead
   count the cached context once per assistant message.
4. `write_tokens/read_tokens` and `read_tokens/write_tokens` — each side as a
   multiple of the other.

A warning line follows: the backends report output per turn but not unique new
input tokens per turn, so `read_tokens` is derived from the last turn's
context. The stats assume an **append-only history** — they do not apply to
traces whose messages were removed (e.g. `/compact`); traces are append-only
logs (one snapshot per model turn), so mid-trace removals cannot occur, and a
compaction shows up only as a later trace starting smaller.

They also assume **preserve-thinking** is on: the derivation subtracts all
completion tokens from the context, but if reasoning is not resent in history
those tokens were written without ever occupying context, distorting read
low. Verify once request params are logged as trace metadata.

Shares are percentages of the total. The reasoning / tool calls / content output
breakdown is deliberately not repeated here: the reasoning/final split is already
visible in the `--all` table's columns and the totals row.

The previous "unique input" (new input = prompt − cached) comparison and the
output-split lines were removed from the summary. The split arithmetic still
lives in `output_split.py` (and `chat_viewer_web/src/lib/output-split.ts`) for
future use; the web viewer has not been synced to the read/write summary yet.

For a future optional detail view, consider **TTFT, queue time and mean ITL**.
They are deliberately absent from the summary. vLLM's overall output rate includes
prefill and is not displayed; the verbatim metric remains in the saved trace.

## SGLang OpenAI streaming

Discovery recognizes `owned_by: "sglang"` from `/v1/models`. Requests made through
the model-parameter builder enable `stream_options.include_usage`,
`return_spec_tokens_details`, and `return_cached_tokens_details` for this backend.
Cache reporting also depends on the server's `--enable-cache-report` setting.

SGLang sends `sglext.spec_tokens_details` in an empty-choices chunk, followed by a
separate usage chunk. Both trigger trace capture, and their metadata is merged
without changing the incoming objects. Null placeholders do not erase stats from
an earlier chunk. A normal finish marker also saves a trace if usage is omitted.
Per-assistant messages, top-level `last_sse`, live socket updates,
trace restoration, Python and Svelte viewers retain/display these fields:

| SGLang field | Display |
| --- | --- |
| `usage.prompt_tokens` | Total prompt count; subtract cached for new input |
| `usage.prompt_tokens_details.cached_tokens` | Cached count |
| `usage.completion_tokens` | Generated output, including reasoning |
| `usage.reasoning_tokens` | Reasoning count (SGLang uses a flat usage field) |
| `spec_num_correct_drafts / spec_num_proposed_drafts` | Accepted/proposed draft ratio |
| `spec_accept_rate` | Acceptance percentage, one decimal place |
| `spec_accept_length` | Mean acceptance length |

The complete `sglext` object is saved verbatim, including histograms and cache
breakdowns that do not yet have dedicated display columns. Multi-choice arrays
are preserved without attributing one choice's speculative counters to another.

On deployments with the timing extension enabled, the Python summary reads
`timings.choices`. A single timing choice supplies TTFT, queue time, and decode
throughput when reported. Its token counts also let the summary work when
`usage` is absent.

Verified against the live GLM 5.3 Flash server on 2026-10-23: separate speculative
and usage chunks, and cached prompt counts on a repeated prompt.

Primary implementation references:

- [SGLang streaming response and terminal chunks](https://github.com/sgl-project/sglang/blob/main/python/sglang/srt/entrypoints/openai/serving_chat.py)
- [SGLang usage and extension schemas](https://github.com/sgl-project/sglang/blob/main/python/sglang/srt/entrypoints/openai/protocol.py)
- [SGLang usage accounting](https://github.com/sgl-project/sglang/blob/main/python/sglang/srt/entrypoints/openai/usage_processor.py)
