local log = require("devtools.logs.logger").universal()
local files = require("ask-openai.helpers.files")
local llama_server_client = require("ask-openai.backends.llama_cpp.llama_server_client")
local messages = require("devtools.messages")
local tables = require("ask-openai.helpers.tables")
local config = require("ask-openai.config")
local TxChatMessage = require("ask-openai.agents.messages.tx")

--- see https://platform.openai.com/docs/api-reference/chat/create
---@class AgentTrace
---@field messages TxChatMessage[]
---@field params ChatParams
---@field last_request CurlRequest|nil
---@field base_url string
---@field summary string
---@field already_sent boolean -- whether follow-up send for this request has been dispatched
---@field cancelled boolean -- true when this request was interrupted/aborted; ignore its tool results
---@field pending_compaction boolean -- true when a /compact turn is in flight; the final response compacts the history (see compact_with_summary)
---@field tool_cancel_fns fun()[] -- one cooperative-cancel fn per in-flight tool call (parallel tool calling)
local AgentTrace = {}

---@param params ChatParams
---@param base_url string
---@return AgentTrace
function AgentTrace:new(params, base_url)
    self = setmetatable({}, { __index = AgentTrace })
    self.messages = params.messages or {}
    -- FYI think of params as the next request params
    self.params = params or {}
    -- if I want a history of requests I can build that separately
    self.last_request = nil
    self.already_sent = false
    self.cancelled = false
    self.pending_compaction = false
    self.tool_cancel_fns = {}
    self.start_time = os.time() -- use as identifier for grouping and writing to disk
    if not base_url then
        error("missing base_url" .. tostring(base_url))
    end
    self.base_url = base_url
    self.summary = ""
    return self
end

---@param request CurlRequest
function AgentTrace:set_last_request(request)
    self.last_request = request
    self.already_sent = false
    self.cancelled = false
    self.tool_cancel_fns = {}
    require("ask-openai.agents.live_trace_stream").begin_request(self, request)
end

---@param message TxChatMessage
function AgentTrace:add_message(message)
    if not message.role then
        -- TODO do I really want to blow up here?
        local error_message = "message.role is missing: " .. vim.inspect(message)
        vim.notify(error_message, vim.log.levels.ERROR)
        log:error(error_message)
        error(error_message)
    end
    table.insert(self.messages, message)
    require("ask-openai.agents.live_trace_stream").changed(self)
end

--- Replace the conversation history with a compacted scaffold: keep the standing
--- system/developer instructions, then a single user message carrying the summary.
--- Called after a /compact-style turn's final response (see AgentsFrontend.compact_trace);
--- the compaction response itself is NOT kept in messages (its content becomes the summary).
---@param summary string -- the model's compaction summary of the prior conversation
function AgentTrace:compact_with_summary(summary)
    local compacted_messages = {}
    for _, message in ipairs(self.messages) do
        local is_standing_instructions = message.role == "system" or message.role == "developer"
        if is_standing_instructions then
            table.insert(compacted_messages, message)
        end
    end
    local header = "[The conversation was compacted to save context: everything before this point was replaced by the summary below. Continue assisting the user from this summary.]"
    table.insert(compacted_messages, TxChatMessage:user_context(header .. "\n\n" .. summary))
    self.messages = compacted_messages
    self.pending_compaction = false
end

---@return table body
function AgentTrace:next_curl_request_body()
    local body = {
        -- FYI keep in mind the messages you send DO not mirror the ones you've received...
        --  each turn adds one assistant response message and then you feed in a user message (follow up)...
        --    but if you send prefill assistant message... you'll want to discard that in your response messages (if it were kept somehow, not sure it is, cannot quite recall)
        --      you only want to collect the synthetic, rendered assistant message into ONE new assistant message
        --        could be analysis + final
        --        could be analysis + tool call
        --        thse are the two likely paths right now
        --        you can prefill that analysis
        --        you can actually prefill bogus messages too!
        messages = tables.shallow_copy(self.messages),
    }
    -- PRN keep/drop thinking myself? btw clone messages before changing them
    -- merge params onto root of body:
    for k, v in pairs(self.params) do
        body[k] = v
    end
    return body
end

--- Calls the LLM to generate a summary of this trace.
--- Zeros out `summary` before making the request, then sets the response on completion.
function AgentTrace:create_summary()
    local trace_json = vim.json.encode(self.messages)

    local body = {
        messages = {
            {
                role = "system",
                content = [[Given a serialized AgentTrace (containing messages, params, and request metadata), provide a concise one‑sentence summary of the conversation's purpose. This summary will be shown to users to pick from a list of threads to resume.]],
            },
            {
                role = "user",
                content = "Summarize this trace:\n" .. trace_json,
            },
        },
    }

    local summarizer_url = config.get_endpoints().summarizer.base_url
    local response = llama_server_client.v1_chat_completions(summarizer_url, body)
    if response and response.body and response.body.choices and response.body.choices[1] then
        self.summary = response.body.choices[1].message.content or ""
    end

    return self
end

function AgentTrace:dump()
    -- log:luaify_trace("last_request's AccumulatedCompletions", self.last_request.curl_accum)
    -- log:luaify_trace("trace's TxChatMessages (history, sent on followup/toolresults)", self.messages)
    log:luaify_trace("AgentTrace:dump", self)
    messages:ensure_open()
    messages:append(vim.inspect(self))
end

--- Saves the trace data to a JSON file named `test.json` in the current directory.
function AgentTrace:save()
    local json_content = vim.json.encode(self)

    local file_path = "test.json"
    local file_handle = io.open(file_path, "w")
    if not file_handle then
        error("Failed to open file for writing: " .. file_path)
    end

    file_handle:write(json_content)
    file_handle:close()
end

function AgentTrace:load(file)
    local file = "test.json"
    local json = files.read_text(file)
    log:info("json", json)
    if not json then
        return nil
    end
    return vim.json.decode(json)
end

return AgentTrace
