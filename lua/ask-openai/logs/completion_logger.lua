local log = require("devtools.logs.logger").universal()
local json = require("dkjson")
local tables = require("ask-openai.helpers.tables")
local ansi = require("devtools.ansi")

local M = {}

--- Per-trace-file bookkeeping for append-only writes.
---
--- The trace file is rebuilt from scratch on every completion (the request body carries the
--- whole conversation history), but the disk file only needs NEW records appended:
--- `processed_sources` tracks the exact tables already committed to disk, and
--- `logged_completion_metadata` tracks completions already logged (see partition_new_records).
---
---@class TraceAppendState
---@field processed_sources table<table, boolean> -- `_source` references already committed to disk (append-only cursor)
---@field logged_completion_metadata table<table, boolean> -- metadata tables of appended completion records; the assistant message republishing a completion on the next request shares this table (TxChatMessage:from_assistant_accumulated_message), so it is not appended again

---@type table<string, TraceAppendState> -- keyed by trace file path
local trace_append_states = {}

---@param request CurlRequest
---@param frontend StreamingFrontend
---@return string save_dir
---@return string trace_id
function M.log_request_with(request, frontend)
    local save_dir = vim.fn.stdpath("state") .. "/ask-openai"
    if request.type ~= "" then
        -- add `agents/` or `fim/` or `rewrite/` intermediate path
        save_dir = save_dir .. "/" .. request.type
    end
    local trace_id = tostring(request.start_time)
    if frontend.trace then
        -- multi-turn traces use trace's start_time
        trace_id = tostring(frontend.trace.start_time)
    end
    return save_dir, trace_id
end

--- Encode a trace record to JSON
---@param record table
local function encode_record(record)
    return json.encode(record, {
        exception = function(reason, bad_value, _, default_message)
            -- FYI vim.NIL shouldn't ever happen, still handle it and log an error
            if reason == "unsupported type" and bad_value == vim.NIL then
                log:error("encountered vim.NIL when it should not be present in completion_logger", reason, bad_value, default_message)
                return "null"
            end

            return nil, default_message
        end,
    })
end

---@param request CurlRequest
---@param frontend StreamingFrontend
---@param accumulated_completion AccumulatedCompletion
---@return table[] records
local function build_chat_trace_records(request, frontend, accumulated_completion)
    -- TODO! 2026-11-29 add turn start/end records
    -- TODO! 2026-11-29 add record w/ type=request_body per turn (see what I did in build_raw_trace_records for ideas
    -- FYI append instead of replace full file is implemented: save_records diffs against the
    -- per-trace TraceAppendState and appends only records not yet on disk

    local messages_snapshot = tables.shallow_copy(request.body.messages or {})
    table.insert(messages_snapshot, accumulated_completion)

    local records = {}
    local tools = request.body.tools
    -- TODO copy request parameters per turn too into separate record type="request"?
    if type(tools) == "table" and #tools > 0 then
        table.insert(records, {
            type = "tools",
            tools = vim.deepcopy(tools),
            -- FYI the tool definitions table is stable across a trace's requests (AgentTrace.params),
            -- so this record is appended exactly once
            _source = tools,
        })
    end
    for _, message in ipairs(messages_snapshot) do
        -- clone so we can move metadata to metadata.response
        -- without mutating the accumulated_message still held in-memory
        local message_clone = vim.deepcopy(message)
        local message_metadata = message_clone.metadata
        message_clone.metadata = nil

        table.insert(records, {
            type = "message",
            message = message_clone,
            metadata = { response = message_metadata },
            -- FYI the original table (request-body message, or the accumulated completion as the
            -- snapshot's last element) is the append-only cursor key: reference identity survives
            -- into later requests, so already-logged records are skipped instead of re-appended
            _source = message,
        })
    end
    return records
end

---@param request CurlRequest
---@param frontend StreamingFrontend
---@param accumulated_completion AccumulatedCompletion
---@return table[] records
local function build_raw_trace_records(request, frontend, accumulated_completion)
    -- rest of body as metadata
    local request_metadata = vim.deepcopy(request.body)
    request_metadata.prompt = nil -- drop prompt so we don't log twice

    return {
        -- FYI these are synthetic messages based on raw input/output
        -- TODO once I am happy with the new format for raw too, update the chat viewers
        {
            type = "raw_prompt",
            content = request.body and request.body.prompt,
            -- log request parameters under metadata.request
            metadata = { request = request_metadata },
            _source = request,
        },
        {
            type = "raw_completion",
            content = accumulated_completion.content,
            -- accumulated_completion is the "response"
            -- hence metadata.response
            metadata = { response = accumulated_completion.metadata },
            _source = accumulated_completion,
        },
    }
end

--- Shallow copy of a record with internal `_`-prefixed fields (append-cursor bookkeeping) removed
---@param record table
---@return table
local function public_record(record)
    local public = {}
    for key, value in pairs(record) do
        local is_internal_field = type(key) == "string" and key:sub(1, 1) == "_"
        if not is_internal_field then
            public[key] = value
        end
    end
    return public
end

--- Split built records into the ones not yet on disk vs the ones already appended.
---
--- Every record carries `_source`: the exact table it was derived from (request-body message,
--- accumulated completion, tool definitions table, or request). Reference identity is the cursor:
--- trace.messages only grows within a trace, so the new records are always a suffix of the
--- rebuilt record list. A record is skipped when either:
--- * its `_source` was already committed to disk (repeated saves for the same request, or
---   messages from earlier turns), or
--- * it's an assistant message republishing an already-logged completion: the frontend adds the
---   completion to trace.messages as a message whose `.metadata` IS the completion's metadata
---   table (TxChatMessage:from_assistant_accumulated_message), so each response appears exactly
---   once in the trace instead of once as the completion and again as a sent message.
---
---@param records table[]
---@param state TraceAppendState
---@return table[] records_to_append
---@return table[] new_sources -- sources covered by records_to_append; commit them after a successful write
local function partition_new_records(records, state)
    ---@type table[]
    local records_to_append = {}
    ---@type table[]
    local new_sources = {}
    for _, record in ipairs(records) do
        local source = record._source
        local is_already_committed = source ~= nil and state.processed_sources[source] == true
        local is_republished_completion = source ~= nil
            and source.metadata ~= nil
            and state.logged_completion_metadata[source.metadata] == true
        local is_new_record = not is_already_committed and not is_republished_completion
        if is_new_record then
            table.insert(records_to_append, record)
            if source ~= nil then
                table.insert(new_sources, source)
            end
        end
    end
    return records_to_append, new_sources
end

---@param request CurlRequest
---@param frontend StreamingFrontend
---@param records table[]
local function save_records(request, frontend, records)
    local save_dir, trace_id = M.log_request_with(request, frontend)
    -- FYI io write (below) fails if this doesn't exist:
    vim.fn.mkdir(save_dir, "p")
    local path = save_dir .. "/" .. trace_id .. "-trace.jsonl"

    local state = trace_append_states[path]
    if state == nil then
        state = { processed_sources = {}, logged_completion_metadata = {} }
        trace_append_states[path] = state
    end

    local records_to_append, new_sources = partition_new_records(records, state)
    local appended_count = #records_to_append
    if appended_count == 0 then
        -- FYI SSEs arriving after "done" re-trigger log_sse_to_request for the same request:
        -- every record is already on disk, so there's nothing new to append
        log:info("save_records: nothing new to append", { path = path, total_records = #records })
        return
    end

    local vars = { request = request, frontend = frontend, records = records, appended = appended_count, path = path }
    log:info("save_records", vars)

    -- * append-only: open in append mode and add just the new records; the file is never rewritten
    local file = io.open(path, "a")
    if file then
        for _, record in ipairs(records_to_append) do
            file:write(encode_record(public_record(record)) .. "\n")
        end
        file:close()
        -- FYI commit the cursor only after the records made it to disk,
        -- so a failed write retries on the next save instead of losing records
        for _, source in ipairs(new_sources) do
            state.processed_sources[source] = true
            local source_metadata = source.metadata
            if source_metadata ~= nil then
                state.logged_completion_metadata[source_metadata] = true
            end
        end
    else
        log:error("save_records: failed to open trace file for appending: " .. path)
    end
end

---@param request CurlRequest
---@param frontend StreamingFrontend
function M.log_sse_to_request(request, frontend)
    -- * accumulation already happened upstream (curl backend); consume it here
    local accumulated_completion = request.curl_accum
    assert(accumulated_completion ~= nil, "completion_logger.log_sse_to_request: request.curl_accum must exist (accumulate via AccumulatedCompletion in the backend before calling)")

    if accumulated_completion.metadata.done == nil then
        return
    end

    local completion_type = accumulated_completion.completion_type
    local build = completion_type == "chat" and build_chat_trace_records
        or completion_type == "raw" and build_raw_trace_records
    if not build then return end
    -- Queued after the frontend redraw. Keep the same append cursor across
    -- repeated done/usage events without retaining the frontend in trace state.
    vim.schedule(function()
        local records = build(request, frontend, accumulated_completion)
        if frontend.trace_record then
            local extra = frontend.trace_record()
            if extra then
                extra._source = accumulated_completion
                table.insert(records, extra)
            end
        end
        M.save_records(request, frontend, records)
    end)
end

M.save_records = save_records -- exposed for test stubbing; not part of the public API

return M
