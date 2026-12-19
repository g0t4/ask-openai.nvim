local log = require("devtools.logs.logger").universal()
local ansi = require("devtools.ansi")
local completion_stats = require("ask-openai.backends.completion_stats")
local response_metadata = require("ask-openai.backends.response_metadata")
local SSEDeltaWrapped = require("ask-openai.backends.sse_delta_wrapped")
local ToolCall = require("ask-openai.agents.tools.tool_call")
local time = require("ask-openai.helpers.time")

---@class AccumulatedCompletion
---@field index integer -- usually 0 (single-choice requests)
---@field role? string
---@field content? string
---@field reasoning_content? string
---@field finish_reason? string
---@field tool_calls ToolCall[] -- empty if none
---@field metadata table
---@field generation_settings? table
---@field truncated? boolean
---@field completion_type "raw"|"chat"|nil -- detected once an SSE carrying raw or chat payload arrives
local AccumulatedCompletion = {}
AccumulatedCompletion.__index = AccumulatedCompletion

---@return AccumulatedCompletion
function AccumulatedCompletion.new()
    return setmetatable({ metadata = {}, tool_calls = {}, index = 0 }, AccumulatedCompletion)
end

---@param delta table
---@param accumulated_completion AccumulatedCompletion
local function accumulate_delta(delta, accumulated_completion)
    if type(delta) ~= "table" then
        return
    end

    if delta.role ~= nil then
        accumulated_completion.role = delta.role
    end

    local reasoning_content = SSEDeltaWrapped.new(delta):reasoning()
    if reasoning_content ~= nil then
        accumulated_completion.reasoning_content = (accumulated_completion.reasoning_content or "") .. reasoning_content
    end

    if delta.content ~= nil then
        accumulated_completion.content = (accumulated_completion.content or "") .. delta.content
    end

    local calls = delta.tool_calls
    if calls == nil then
        return
    end

    for _, call_delta in ipairs(calls) do
        if type(call_delta) ~= "table" then
            goto continue
        end

        local call_index = call_delta.index
        if call_index == nil then
            -- fall back to next available slot
            call_index = #accumulated_completion.tool_calls
        end

        local parsed_call = accumulated_completion.tool_calls[call_index + 1]
        if parsed_call == nil then
            parsed_call = ToolCall:new {
                id = call_delta.id,
                index = call_index,
                type = call_delta.type,
            }
            table.insert(accumulated_completion.tool_calls, parsed_call)
        end

        local func = call_delta["function"] -- FYI "function" is keyword (lua)
        if func ~= nil then
            parsed_call["function"] = parsed_call["function"] or {}

            if func.name ~= nil then
                --   => if that changes, add unit tests to verify observed splits
                parsed_call["function"].name = func.name
            end

            if func.arguments ~= nil then
                -- accumuluate each chunk
                parsed_call["function"].arguments =
                    (parsed_call["function"].arguments or "")
                    .. func.arguments
            end
        end
        ::continue::
    end
end

---@param sse_wrapped SSEWrapped
function AccumulatedCompletion:add_sse(sse_wrapped)
    -- PRN for troubleshooting we could track the list of SSEs
    local sse = sse_wrapped.sse_parsed

    -- * detect raw vs chat and warn if the SSEs disagree (should never happen)
    local detected_type = nil
    if type(sse.choices) == "table" then
        detected_type = "chat"
    elseif sse.content ~= nil then
        detected_type = "raw"
    end
    if detected_type ~= nil then
        if self.completion_type == nil then
            self.completion_type = detected_type
        elseif self.completion_type ~= detected_type then
            local label = "AccumulatedCompletion.add_sse: mixed completion types (" .. self.completion_type .. " then " .. detected_type .. "); this should not happen"
            log:error(ansi.white_on_red(label), vim.inspect(sse))
        end
    end

    -- * metadata accumulation (shared with downstream)
    response_metadata.accumulate_metadata(sse_wrapped, self)
    -- Keep raw FIM diagnostics out of chat metadata sent to the trace logger.
    if type(sse.generation_settings) == "table" then self.generation_settings = sse.generation_settings end
    if sse.truncated then self.truncated = true end

    -- * raw completions (/v1/completions)
    if detected_type == "raw" then
        self.content = (self.content or "") .. sse.content
    end

    -- * chat completions (/v1/chat/completions)
    if detected_type == "chat" then
        for _, choice in ipairs(sse.choices) do
            if type(choice) ~= "table" then
                goto continue
            end

            self.content = self.content or ""

            local choice_index = choice.index
            if choice_index ~= nil and choice_index ~= 0 then
                -- we assume one max choice (index == 0); anything else is a busted scenario
                local message = "AccumulatedCompletion.add_sse bust: choice index " .. tostring(choice_index) .. " not supported (expected 0). This should not happen; please report."
                log:error(message, vim.inspect(sse))
                error(message)
            end

            self.index = 0

            if choice.finish_reason ~= nil then
                self.finish_reason = choice.finish_reason
            end

            accumulate_delta(choice.delta, self)

            ::continue::
        end
    end

    -- log:info("AccumulatedCompletion.add_sse", {
    --     content = self.content,
    --     reasoning_content = self.reasoning_content,
    --     role = self.role,
    --     finish_reason = self.finish_reason,
    --     tool_calls = self.tool_calls,
    --     metadata = self.metadata,
    -- })
end

---@return boolean
function AccumulatedCompletion:any_outstanding_tool_calls()
    -- TODO I don't think we can determine this before self.metadata.done (or a better top level signal actually)
    return vim.iter(self.tool_calls):any(function(tool_call)
        return tool_call:is_outstanding()
    end)
end

---@return boolean
function AccumulatedCompletion:is_still_streaming()
    -- done means all timing records have been accumulated; finish_reason arrives first
    return self.metadata == nil or self.metadata.done == nil
end

---@return boolean
function AccumulatedCompletion:is_done_streaming()
    return not self:is_still_streaming()
end

--- Calculate on demand so reports after finish_reason always participate.
---@return CompletionStats?
function AccumulatedCompletion:stats()
    return completion_stats.calculate(self.metadata)
end

--- At transport EOF, usage-only responses and partial timing reports are final too.
function AccumulatedCompletion:finish()
    if self:is_done_streaming() then return end
    local stats = self:stats()
    self.metadata.done = true
    self.metadata.finished_at = time.timestamp_utc_now()
    if stats then
        self.metadata.backend = stats.backend
    else
        self.metadata.backend = self.metadata.backend or "missing_metrics"
    end
end

return AccumulatedCompletion
