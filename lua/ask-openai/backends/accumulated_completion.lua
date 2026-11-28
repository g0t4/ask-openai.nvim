local log = require("devtools.logs.logger").universal()
local response_metadata = require("ask-openai.backends.response_metadata")
local SSEDeltaWrapped = require("ask-openai.backends.sse_delta_wrapped")

---@class AccumulatedCompletion
---@field content? string
---@field reasoning_content? string
---@field role? string
---@field finish_reason? string
---@field metadata table
local AccumulatedCompletion = {}
AccumulatedCompletion.__index = AccumulatedCompletion

---@return AccumulatedCompletion
function AccumulatedCompletion.new()
    return setmetatable({ metadata = {} }, AccumulatedCompletion)
end

---@param delta table
---@param accumulated_completion AccumulatedCompletion
local function accumulate_delta(delta, accumulated_completion)
    if type(delta) ~= "table" then
        return
    end

    if delta.role ~= nil and delta.role ~= vim.NIL then
        accumulated_completion.role = delta.role
    end

    local reasoning_content = SSEDeltaWrapped.new(delta):reasoning()
    if reasoning_content ~= nil and reasoning_content ~= vim.NIL then
        accumulated_completion.reasoning_content = (accumulated_completion.reasoning_content or "") .. reasoning_content
    end

    if delta.content ~= nil and delta.content ~= vim.NIL then
        accumulated_completion.content = (accumulated_completion.content or "") .. delta.content
    end
end

---@param sse_wrapped SSEWrapped
function AccumulatedCompletion:add_sse(sse_wrapped)
    local sse = sse_wrapped.sse_parsed

    -- * metadata accumulation (shared with downstream)
    response_metadata.accumulate_metadata(sse_wrapped, self)

    -- * raw completions (/v1/completions)
    if sse.content ~= nil and sse.content ~= vim.NIL then
        self.content = (self.content or "") .. sse.content
    end

    -- * chat completions (/v1/chat/completions)
    if type(sse.choices) == "table" then
        for _, choice in ipairs(sse.choices) do
            if type(choice) == "table" then
                accumulate_delta(choice.delta, self)
                if choice.finish_reason ~= nil and choice.finish_reason ~= vim.NIL then
                    self.finish_reason = choice.finish_reason
                end
            end
        end
    end

    log:info("AccumulatedCompletion.add_sse", {
        content = self.content,
        reasoning_content = self.reasoning_content,
        role = self.role,
        finish_reason = self.finish_reason,
        metadata = self.metadata,
    })
end

return AccumulatedCompletion
