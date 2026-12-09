local values = require("ask-openai.helpers.values")

-- FYI this wrapper is the ONLY place that knows the shape of an SSE. That's the point:
-- callers ask for intent (has_choice/first_choice/model/finish_reason) instead of poking
-- at delta fields, so the shape can change (or a backend's SSE shape differ) without a
-- hunt through parsers and frontends.
-- TODO! we might be close to nobody needing to touch (or even know about) deltas at all:
--   AgentsFrontend.on_parsed_data_sse no longer inspects deltas whatsoever (it just
--   publishes/redraws whatever AccumulatedCompletion has so far - see
--   backends/accumulated_completion.lua, which is the sole delta consumer), and
--   has_choice() currently has no production callers (only no_choices() delegates to it).
--   PRN if a consumer can be served entirely from AccumulatedCompletion, the delta-aware
--   accessors can go away and SSEWrapped shrinks to "was there a chunk, and what meta
--   came with it".
---@class SSEWrapped
---@field sse_parsed LlamaServerSSEBase
local SSEWrapped = {}

---@param sse_parsed LlamaServerSSEBase
---@return SSEWrapped
function SSEWrapped.new(sse_parsed)
    sse_parsed = values.nil_ify(sse_parsed) -- mutates in place
    return setmetatable({ sse_parsed = sse_parsed }, { __index = SSEWrapped })
end

---@return boolean
function SSEWrapped:has_choice()
    local choices = self.sse_parsed.choices
    if choices == nil or #choices == 0 then
        return false
    end
    if #choices > 1 then
        local log = require("devtools.logs.logger").universal()
        log:warn("SSEWrapped: has > 1 choice, raw data: " .. vim.inspect(self.sse_parsed))
    end
    return true
end

---@return LlamaServerChatCompletionSSE_Choice?
function SSEWrapped:first_choice()
    if self:no_choices() then
        return nil
    end
    return self.sse_parsed.choices[1]
end

---@return LlamaServerChatCompletionSSE_Choice[]
function SSEWrapped:all_choices()
    return self.sse_parsed.choices or {}
end

---@return boolean
function SSEWrapped:no_choices()
    return not self:has_choice()
end

---@return boolean
function SSEWrapped:has_error()
    return self.sse_parsed.error ~= nil
end

---@return string?
function SSEWrapped:model()
    return self.sse_parsed.model
end

---@return string?
function SSEWrapped:finish_reason()
    local first_choice = self:first_choice()
    if first_choice == nil then
        return nil
    end
    return first_choice.finish_reason
end

---@return boolean
function SSEWrapped:is_finished()
    return self:finish_reason() ~= nil
end

---@param message string
function SSEWrapped:log(message)
    local log = require("devtools.logs.logger").universal()
    log:info(message, self.sse_parsed)
end

return SSEWrapped
