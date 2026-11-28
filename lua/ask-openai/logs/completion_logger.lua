local log = require("devtools.logs.logger").universal()
local json = require("dkjson")
local tables = require("ask-openai.helpers.tables")
local ansi = require("devtools.ansi")

local AccumulatedCompletion = require("ask-openai.backends.accumulated_completion")

local M = {}

---@param request CurlRequest|CurlRequestForTrace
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

--- Encode a trace record to JSON, mapping vim.NIL to null.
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

---@param request CurlRequest|CurlRequestForTrace
---@param frontend StreamingFrontend
---@param accumulated_completion AccumulatedCompletion
---@return table[] records
local function build_chat_trace_records(request, frontend, accumulated_completion)
    -- TODO jsonl records:
    -- TODO add turn start/end records
    -- TODO add record w/ type=request_body per turn (see what I did in build_raw_trace_records for ideas
    -- TODO add record w/ type=tools at start of trace? and if ever changed

    local messages_snapshot = tables.shallow_copy(request.body.messages or {})
    table.insert(messages_snapshot, accumulated_completion)

    local records = {}
    for _, message in ipairs(messages_snapshot) do
        -- clone so we can strip metadata from the message itself without
        -- mutating the accumulated_message object still held in-memory
        local message_clone = vim.deepcopy(message)
        local message_metadata = message_clone.metadata
        message_clone.metadata = nil

        table.insert(records, {
            type = "message",
            message = message_clone,
            metadata = { response = message_metadata },
        })
    end
    return records
end

---@param request CurlRequest|CurlRequestForTrace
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
            metadata = { request = request_metadata },
        },
        {
            type = "raw_completion",
            content = accumulated_completion.content,
            metadata = { response = accumulated_completion.metadata },
        },
    }
end

---@param request CurlRequest|CurlRequestForTrace
---@param frontend StreamingFrontend
---@param records table[]
local function save_records(request, frontend, records)
    local save_dir, trace_id = M.log_request_with(request, frontend)
    -- FYI io write (below) fails if this doesn't exist:
    vim.fn.mkdir(save_dir, "p")
    local path = save_dir .. "/" .. trace_id .. "-trace.jsonl"

    local vars = { request = request, frontend = frontend, records = records, path = path }
    log:info("save_records", vars)

    local file = io.open(path, "w")
    if file then
        for _, record in ipairs(records) do
            file:write(encode_record(record) .. "\n")
        end
        file:close()
    end
end

---@param sse_wrapped SSEWrapped
---@param request CurlRequest|CurlRequestForTrace
---@param frontend StreamingFrontend
function M.log_sse_to_request(sse_wrapped, request, frontend)
    -- * accumulation already happened upstream (curl backend); consume it here
    local accumulated_completion = request.curl_accum
    if accumulated_completion == nil then
        -- non-curl callers (tests, others): accumulate here
        accumulated_completion = AccumulatedCompletion.new()
        request.curl_accum = accumulated_completion
    end
    if accumulated_completion._last_added_sse ~= sse_wrapped then
        accumulated_completion:add_sse(sse_wrapped)
    end

    if accumulated_completion.metadata.done == nil then
        return
    end

    local sse_parsed = sse_wrapped.sse_parsed
    if sse_parsed.choices ~= nil then
        vim.schedule(function()
            M.save_records(request, frontend, build_chat_trace_records(request, frontend, accumulated_completion))
        end)
    elseif sse_parsed.content ~= nil then
        vim.schedule(function()
            M.save_records(request, frontend, build_raw_trace_records(request, frontend, accumulated_completion))
        end)
    end
end

M.save_records = save_records -- exposed for test stubbing; not part of the public API

return M
