local log = require("devtools.logs.logger").universal()
local json = require("dkjson")
local tables = require("ask-openai.helpers.tables")
local ansi = require("devtools.ansi")

local M = {}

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
    -- TODO look into append instead of replace full file (especially once we have multi-turn where I don't currently track turns and would have to recompute that every time?

    local messages_snapshot = tables.shallow_copy(request.body.messages or {})
    table.insert(messages_snapshot, accumulated_completion)

    local records = {}
    local tools = request.body.tools
    -- TODO copy request parameters per turn too into separate record type="request"?
    if type(tools) == "table" and #tools > 0 then
        table.insert(records, {
            type = "tools",
            tools = vim.deepcopy(tools),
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
        },
        {
            type = "raw_completion",
            content = accumulated_completion.content,
            -- accumulated_completion is the "response"
            -- hence metadata.response
            metadata = { response = accumulated_completion.metadata },
        },
    }
end

---@param request CurlRequest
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
    if completion_type == "chat" then
        vim.schedule(function()
            M.save_records(request, frontend, build_chat_trace_records(request, frontend, accumulated_completion))
        end)
    elseif completion_type == "raw" then
        vim.schedule(function()
            M.save_records(request, frontend, build_raw_trace_records(request, frontend, accumulated_completion))
        end)
    end
end

M.save_records = save_records -- exposed for test stubbing; not part of the public API

return M
