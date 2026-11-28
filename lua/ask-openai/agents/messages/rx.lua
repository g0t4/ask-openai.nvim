---@class RxAccumulatedMessage
---@field role? string
---@field index integer -- TODO! this appears to be Rx side only (it is not in OpenAI docs for chat completions endpoint, on any message type)... I believe I just need choice.index if there are multiple response rx_messages for one request ... but I wouldn't need it on the rx_message... just the dict that looksup rx mesage by choice.index ... IOTW I think I can remove tracking index ... ALSO choice.index is always 0 b/c it is PER response!
---@field content? string
---@field _verbatim_content? string -- hack for  <tool_call>... leaks (can be removed if fixed)
---@field reasoning_content? string
---@field finish_reason? string
---@field tool_call_id? string
---@field name? string
---@field tool_calls ToolCall[] -- empty if none
---@field last_sse? LlamaServerSSEBase -- TODO! 2026-11-28 remove all last_sse usages as it is no longer set
---@field metadata table -- TODO! type this on new AccumulatedCompletion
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
