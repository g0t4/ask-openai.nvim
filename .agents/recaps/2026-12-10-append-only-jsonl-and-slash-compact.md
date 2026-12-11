# Recap: append-only JSONL trace + skill slash-command attachment + /compact

Repo: ask-openai.nvim (agents frontend / trace logging). 2026-06 session.

## Goal

Two related upgrades to the agents conversation pipeline:

1. Make the per-trace JSONL file (`<stdpath state>/ask-openai/agents/<trace_id>-trace.jsonl`)
   **append-only** instead of rewriting the whole file on every completion.
2. Let user messages **after the first** carry skill slash commands (attach any skill
   mid-trace), with `/compact` as the first special case: the model summarizes the
   conversation, then history is replaced by a scaffolded continuation so the same
   trace can keep going with a small context window.

## Work completed

### 1. Append-only JSONL trace — commit `0d72ca4db` (pushed, on origin/master)

- `lua/ask-openai/logs/completion_logger.lua`:
  - Every record now carries a `_source` reference — the exact table it was derived
    from (request-body message, accumulated completion, tools table, or request).
  - Per-trace-file `TraceAppendState` keyed by trace path: `processed_sources`
    (references already on disk) + `logged_completion_metadata` (metadata tables of
    appended completion records).
  - `save_records` opens the file in **append mode** (`"a"`) and writes only records
    whose `_source` is unmarked; the cursor commits **after** a successful write so a
    failed write retries on the next save.
  - **Dedup invariant**: the frontend republishes each assistant response on the next
    request via `TxChatMessage:from_assistant_accumulated_message`, which does
    `tx_message.metadata = accumulated_message.metadata` — the republished message
    *shares the completion's metadata table*. Republished messages (source `.metadata`
    already in `logged_completion_metadata`) are skipped, so each response appears
    exactly once — final file contents match the old rewrite behavior.
    **If that assignment ever clones instead of sharing, append-only dedup breaks**
    (duplicate assistant records). Coupling is commented at `TraceAppendState` and
    `partition_new_records`.
  - Repeated saves for one request (SSEs after done) append nothing; raw traces no
    longer clobber each other when two requests share a `start_time` second.
- `lua/ask-openai/logs/completion_logger_test.lua` (new, 2 tests): multi-turn flow with
  a sentinel line proving append-not-rewrite; republished-assistant dedup; repeated-save
  no-op.
- Confirmed behavior (user OK'd as-is): initial user messages are logged when the
  *first completion finishes*, not before the request; a failed/interrupted first
  request leaves no trace record.

### 2. Skill expansion for follow-ups + /compact — commits `5c4e5e645`, `5c1b5e5a7`

- `lua/ask-openai/frontends/skills.lua`:
  - `strip_slash_command` (moved from prompt_parser) — **fixed the lone-command bug**:
    all removal patterns required whitespace adjacent to the command, so a prompt that
    was just `/my_skill` never matched and the skill was never injected (also affected
    the first-message path). Added a pattern for command-is-entire-text; commands are
    now `vim.pesc`-escaped.
  - `expand_skill_slash_commands(text) -> expanded_text, matched_skill_names` — strips
    commands, appends skill contents (no leading newline when the remainder is blank).
- `lua/ask-openai/frontends/context/prompt_parser.lua`: `render` now uses
  `skills.expand_skill_slash_commands` / `skills.strip_slash_command` (dedup; 144/144
  tests still pass).
- `lua/ask-openai/frontends/skills_test.lua`: was **broken on master** (required
  `skills` — which pulls in devtools — before the path-setup helper). Fixed require
  order; added 13 tests (21/21 pass).
- `lua/ask-openai/agents/trace.lua`: `AgentTrace.pending_compaction` flag +
  `AgentTrace:compact_with_summary(summary)` — replaces history with standing
  system/developer instructions + one `user_context` message carrying the summary.
  `lua/ask-openai/agents/trace_test.lua` (new, 4 tests).
- `lua/ask-openai/agents/frontend.lua`:
  - `expand_user_message_skills(trace, message)` — expands `/skill` in a user message
    about to be sent; sets `pending_compaction` when `compact` matched. Used by
    `send_follow_up_user_message`, `drain_queued_messages`, and both
    `interrupt_agent` delivery paths (queued `/compact` works; the interrupt-message
    path expands the synthesized interruption message too).
  - `compact_trace(trace, accumulated_message)` — fires in `on_curl_exited_successfully`
    when the final response (no tool calls) lands and `pending_compaction` is set:
    `compact_with_summary` + chat marker `--- Conversation compacted; continuing with
    summary ---` + notify. The compaction response stays in the chat buffer and JSONL
    trace; only `trace.messages` is replaced. **The same trace continues** (same JSONL
    file keeps growing) — one feature = one trace, compact to regain context space.
  - `abort_request` / `interrupt_agent` clear the flag so a half-finished compaction
    can't fire on an unrelated later response.
  - Chat displays what was typed (`/compact`); model + trace get the expanded contents.
- `.agents/local/skills/compact.md` (new starter skill; repo-local — copy to
  `~/.agents/skills/` for global use). Structured handoff summary: Goal / Work
  completed / Current state / Next steps / Gotchas & constraints.

## Current state

- Branch `master`, 2 commits ahead of `origin/master` (`5c4e5e645`, `5c1b5e5a7`);
  `0d72ca4db` is already pushed. Working tree clean.
- Full test suite: no new failures vs the pre-existing baseline (identical counts on a
  stashed clean tree): tx_test 3, params_test 1, run_bash_test 3, trace_restorer_test 2,
  llama_server_client_test 8, agents/fake_model_server_test 1 error, predictions
  fake_model_server_test 3 + e2e 1, open_image_test 1, mcp/init_test 1.
- The user's running nvim session predates this code — restart/reload to try `/compact`.

## Next steps / ideas (not started)

- **Recaps directory**: either skill-driven ("save the summary to
  `recaps/<feature-slug>.md` via the write tool" in `compact.md`) or automatic in
  `compact_trace` (e.g. `stdpath("state")/ask-openai/recaps/<start_time>-<title>.md`,
  title generated by the agent). User: "we'll see for now".
- `trace.summary` (session-restore list) goes stale after compacting — regenerable via
  `create_summary` if it matters later.
- Possible scaffold tweaks if desired: start fully blank, or re-seed a fresh system
  message (currently keeps the original system/developer instructions — user approved).
- Follow-up messages could eventually expand replacement slash commands (`/cwd`) too —
  currently skills only, per "just swapping those".

## Gotchas & constraints

- User scale: one trace per nvim instance, typically < 100 messages, max ~500 — the
  module-level `trace_append_states` growth is a non-issue.
- Compaction fires only on a **final** message: tool-call "research" turns run
  normally; compaction waits for the turn's end (approved).
- `remove_last_message` (existing command) mutates `trace.messages` directly —
  interaction with the append-only cursor: removed-then-re-added messages would append
  again (new table refs), which is arguably correct for a log.
- Tests run via `nvim --headless -c 'PlenaryBustedFile <file>' -c 'qa!'`; test files
  need `require("ask-openai.helpers.test_setup").modify_package_path()` first.
