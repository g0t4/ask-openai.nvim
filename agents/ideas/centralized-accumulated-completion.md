# Idea: One AccumulatedCompletion for all frontends (then revisit *how* we trigger renders)

## Origin

Found while fixing streaming in AgentsFrontend (2026-11-28):

- `12e6c0c45` — `AgentsFrontend.on_parsed_data_sse` bailed out of the delta branch
  without redrawing, so tokens only appeared when the completion finished.
- `68da41d61` — `live_trace_stream.changed` was likewise left on the choice-less
  branch, so the live viewer only got an end-of-stream snapshot.
- `557fffa76` — with both branches identical, the `has_choice()` guard was dead weight
  and got dropped: the frontend no longer touches deltas *at all*.

The frontend became a pure consumer of `request.curl_accum`. That's the shape worth
propagating.

## The claim

`Curl.on_one_data_value` (`backends/curl.lua`) already accumulates *every* SSE onto
`request.curl_accum` **before** calling `frontend.on_parsed_data_sse(sse_wrapped)`,
unconditionally, for all request types. So the accumulation seam is already central —
it's just that not every frontend reads from it.

## Current duplication

### AskRewrite (`rewrites/frontend.lua`)

- Own accumulator: `RewriteFrontend.response.accumulated_chunks` (string concat),
  reset in two places.
- Touches deltas directly: `choice.delta.content`, `SSEDeltaWrapped.new(choice.delta):reasoning()`.
- Needs cancel semantics over the partial text.

=> `AccumulatedCompletion` already provides content + reasoning_content +
`metadata.done`; the hand-rolled `accumulated_chunks` is a subset of it.

### AskPrediction (`predictions/frontend.lua`)

- Halfway there: `_extract_sse_fields(sse_wrapped)` → `prediction:add_chunk_sse(sse_fields)`.
- `predictions/stats.lua` computes stats off the last SSE.
- Existing marker in-code: `TODO! 2026-11-28 pass new accumulate_metadata/AccumulatedCompletion
  here too instead of last sse and stats` (`predictions/frontend.lua`).

=> `_extract_sse_fields` + the stats path are the duplicates to fold in.

### AskAgent (`agents/frontend.lua`)

Already migrated (`5d245d008` "Replace RxAccumulatedMessage with AccumulatedCompletion
in AgentsFrontend"). This is the reference implementation.

## The real difference to reconcile: trigger granularity

Agents re-render the *whole* accumulation each chunk (`update_ui_chat_viewer` builds all
lines and replaces from `current_turn_start_line_base0`). Rewrites/predictions are
incremental renderers — they render "what arrived since last time", which matters for
append-only FIM UI and for their per-token perf metrics.

So this is probably not "frontends adopt full re-render". It's more likely
`AccumulatedCompletion` gaining a cheap **"what changed since mark N"** accessor, with
the frontends choosing their own granularity on top.

## Open question worth revisiting *with* this refactor: what's actually useful to watch?

Token-by-token streaming is a *status indication* you can follow — useful when the model
is slow. At 200 tok/s it's a blur: you're not reading it, you're just confirming it's
alive. Hypothesis: after ~2-3 lines of text the human stops caring about per-token
updates and would be equally (or more) happy seeing **each new line as it arrives** —
fewer redraws, and the thing you actually read lands intact instead of mid-word.

Unsure, and it needs real use to decide, not reasoning from the armchair. Options to
try once the trigger is centralized (which makes them one-line experiments):

1. Per token (today's behavior).
2. Per line (flush when a `\n` arrives, or on a small idle debounce).
3. Adaptive: per token for the first N lines, then per line / coalesced after.
4. Coalesce purely on time (e.g. max 10 redraws/sec) — the live viewer already
   debounces at 50ms in `Publisher:changed`; the nvim buffer has no debounce at all.

Whatever wins should be a property of the *render trigger*, not of each frontend — which
is another argument for centralizing accumulation first.

## Sketch of the migration

1. Give `AccumulatedCompletion` the accessor(s) the incremental consumers need
   ("changed since mark N", plus whatever predictions' stats require).
2. Migrate `PredictionsFrontend`: drop `_extract_sse_fields`/`add_chunk_sse` accumulation
   and the last-SSE stats path (closes the `:209` TODO).
3. Migrate `RewritesFrontend`: drop `accumulated_chunks` in favor of `curl_accum`.
4. Only then revisit granularity (see above) — with three consumers sharing one trigger,
   the experiment is cheap and the comparison is honest.
5. Likely follow-up: `SSEWrapped`'s delta-aware accessors shrink or disappear
   (see the TODO at the top of `backends/sse_wrapped.lua`).

## Payoff

A fuck ton of duplicated accumulation code deleted, one place that knows how an SSE
becomes a message, and the render-trigger question becomes a single knob instead of
three divergent answers.
