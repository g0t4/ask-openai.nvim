require("ask-openai.helpers.test_setup").modify_package_path()
local completion_logger = require("ask-openai.logs.completion_logger")
local TxChatMessage = require("ask-openai.agents.messages.tx")
local AccumulatedCompletion = require("ask-openai.backends.accumulated_completion")
local SSEWrapped = require("ask-openai.backends.sse_wrapped")

--- Build a chat AccumulatedCompletion that is marked done (usage+metrics trigger the done flag)
---@param content string
---@return AccumulatedCompletion
local function make_done_chat_accum(content)
    local accum = AccumulatedCompletion.new()
    accum:add_sse(SSEWrapped.new({ choices = { { delta = { role = "assistant", content = content } } } }))
    accum:add_sse(SSEWrapped.new({ choices = { { delta = {}, finish_reason = "stop" } } }))
    accum:add_sse(SSEWrapped.new({ choices = {}, usage = { total_tokens = 8 }, metrics = { tokens_per_second = 11.7 } }))
    return accum
end

---@param path string
---@return table[]
local function read_records(path)
    local file = io.open(path, "r")
    if file == nil then
        return {}
    end
    local contents = file:read("*a")
    file:close()
    local records = {}
    for line in contents:gmatch("[^\n]+") do
        local is_blank_line = line:match("^%s*$")
        if not is_blank_line then
            table.insert(records, vim.json.decode(line))
        end
    end
    return records
end

---@type string|nil -- trace file under test; set per-test in before_each
local trace_path

---@param expected_count integer
---@return boolean
local function wait_for_record_count(expected_count)
    return vim.wait(2000, function()
        return #read_records(trace_path) >= expected_count
    end, 10)
end

describe("completion_logger append-only JSONL trace", function()
    local original_stdpath
    local temp_state

    before_each(function()
        temp_state = vim.fn.tempname()
        vim.fn.mkdir(temp_state, "p")
        original_stdpath = vim.fn.stdpath
        vim.fn.stdpath = function(kind)
            if kind == "state" then
                return temp_state
            end
            return original_stdpath(kind)
        end
        trace_path = temp_state .. "/ask-openai/agents/2000-trace.jsonl"
    end)

    after_each(function()
        vim.fn.stdpath = original_stdpath
        vim.fn.delete(temp_state, "rf")
    end)

    it("appends one frontend patch after the response even with repeated done events", function()
        local frontend = { trace_record = function() return { type = "patch", patch = "+  café  \n" } end }
        local request = { type = "agents", start_time = 2000, body = {}, curl_accum = make_done_chat_accum("raw") }
        completion_logger.log_sse_to_request(request, frontend)
        completion_logger.log_sse_to_request(request, frontend)
        local drained = false
        vim.schedule(function() drained = true end)
        assert.is_true(vim.wait(2000, function() return drained end))
        local records = read_records(trace_path)
        assert.equals(2, #records)
        assert.equals("raw", records[1].message.content)
        assert.same({ type = "patch", patch = "+  café  \n" }, records[2])
    end)

    it("appends new records per turn and never rewrites the file", function()
        local frontend = { trace = { start_time = 2000 } }
        local system_message = TxChatMessage:system("be helpful")
        local user_message = TxChatMessage:user("hi")

        -- turn 1: system + user in the request body, completion streams back
        local request = { type = "agents", start_time = 100, body = { messages = { system_message, user_message } } }
        local first_accum = make_done_chat_accum("first response")
        request.curl_accum = first_accum
        completion_logger.log_sse_to_request(request, frontend)
        assert.is_true(wait_for_record_count(3))

        local first_turn_records = read_records(trace_path)
        assert.equals(3, #first_turn_records)
        assert.equals("first response", first_turn_records[3].message.content)

        -- sentinel line: proves the file is appended to, not rewritten
        -- (a full rewrite would drop it)
        local sentinel_file = assert(io.open(trace_path, "a"))
        sentinel_file:write('{"type":"sentinel"}\n')
        sentinel_file:close()

        -- turn 2: mimic the frontend republishing the response as an assistant message,
        -- plus a tool result, and a new completion
        local assistant_message = TxChatMessage:from_assistant_accumulated_message(first_accum)
        local tool_message = TxChatMessage:tool_completion("call_1", "tool output")
        local followup_request = {
            type = "agents",
            start_time = 200,
            body = { messages = { system_message, user_message, assistant_message, tool_message } },
        }
        local second_accum = make_done_chat_accum("second response")
        followup_request.curl_accum = second_accum
        completion_logger.log_sse_to_request(followup_request, frontend)
        assert.is_true(wait_for_record_count(6))

        local records = read_records(trace_path)
        -- system, user, first response, sentinel, tool result, second response
        assert.equals(6, #records)
        assert.equals("sentinel", records[4].type)
        assert.equals("tool", records[5].message.role)
        assert.equals("second response", records[6].message.content)

        -- the republished assistant message is NOT appended again (it shares the
        -- completion's metadata table), so each response appears exactly once
        local assistant_record_count = 0
        for _, record in ipairs(records) do
            local is_assistant = record.type == "message" and record.message.role == "assistant"
            if is_assistant then
                assistant_record_count = assistant_record_count + 1
            end
        end
        assert.equals(2, assistant_record_count)
    end)

    it("does not duplicate records when the same request is logged again (SSEs after done)", function()
        local frontend = { trace = { start_time = 2000 } }
        local request = { type = "agents", start_time = 100, body = { messages = {} } }
        local accum = make_done_chat_accum("done response")
        request.curl_accum = accum

        completion_logger.log_sse_to_request(request, frontend)
        assert.is_true(wait_for_record_count(1))

        -- SSEs arriving after done re-trigger log_sse_to_request: nothing new may be appended
        completion_logger.log_sse_to_request(request, frontend)
        vim.wait(100)
        assert.equals(1, #read_records(trace_path))
    end)
end)
