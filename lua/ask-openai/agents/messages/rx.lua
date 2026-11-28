---@class RxAccumulatedMessage
---@field role? string
---@field index integer
---@field content? string
---@field _verbatim_content? string -- hack for  <tool_call>... leaks (can be removed if fixed)
---@field reasoning_content? string
---@field finish_reason? string
---@field tool_call_id? string
---@field name? string
---@field tool_calls ToolCall[] -- empty if none
---@field metadata table
---@field timings? LlamaServerTimings
local RxAccumulatedMessage = {}

-- TODO! 2026-11-27 get rid of this entire piece of shit class as soon as curl backend handles AccumulatedCompletion
--    TODO! then it will be obvious as day the difference between AccumulatedCompletion and what you send back!
---
--- ONLY FOR ACCUMULATING MODEL RESPONSES (over streaming SSEs)
--- NOT FOR BUILDING MESSAGES in a REQUEST (see AgentTrace/TxChatMessage for that)
---
---@return RxAccumulatedMessage
function RxAccumulatedMessage:new()
    self = setmetatable({}, { __index = RxAccumulatedMessage })
    self.tool_calls = {} -- empty == None (enforce invariant)
    self.metadata = {}
    return self
end

---@return boolean
function RxAccumulatedMessage:is_still_streaming()
    -- done means wait for all timing records to be accumulated! finish_reason arrives before (or with) timing records hence we cannot use it to determine streaming or not
    return self.metadata.done
end

---@return boolean
function RxAccumulatedMessage:is_done_streaming()
    return not self:is_still_streaming()
end

return RxAccumulatedMessage
