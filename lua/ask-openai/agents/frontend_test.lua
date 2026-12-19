require("ask-openai.helpers.test_setup").modify_package_path()
local Curl = require("ask-openai.backends.curl")
local logger = require("ask-openai.logs.completion_logger")
local AgentTrace = require("ask-openai.agents.trace")
local frontend = require("ask-openai.agents.frontend")

describe("agent model stats", function()
    local original_save, original_window, original_trace = logger.save_records, frontend.chat_window, frontend.trace
    local buffer
    after_each(function()
        logger.save_records, frontend.chat_window, frontend.trace = original_save, original_window, original_trace
        vim.api.nvim_buf_delete(buffer.buffer_number, { force = true })
    end)

    it("renders the drained SGLang result and counts cached input once in the badge", function()
        local saved, badge, text
        logger.save_records = function(_, _, records) saved = records end
        buffer = {
            buffer_number = vim.api.nvim_create_buf(false, true),
            replace_with_styled_lines_after = function(_, _, lines)
                text = table.concat(lines.turn_lines, "\n")
            end,
        }
        frontend.chat_window = {
            buffer = function() return buffer end,
            pulse_chars = function() end,
            mark_agent_running = function() end,
            set_token_count = function(_, ...) badge = { ... } end,
        }
        local trace = AgentTrace:new({ messages = {} }, "http://test")
        frontend.trace = trace
        local request = { body = { messages = {} }, type = "agents", endpoint = CompletionsEndpoints.v1_chat_completions }
        trace.last_request = request
        Curl.on_one_data_value('{"model":"demo","choices":[{"delta":{"role":"assistant","content":"OK"},"finish_reason":"stop"}]}', frontend, request)
        Curl.on_one_data_value('{"choices":[],"timings":{"choices":[{"decode_throughput":100}]}}', frontend, request)
        Curl.on_one_data_value('{"choices":[],"usage":{"prompt_tokens":12,"prompt_tokens_details":{"cached_tokens":10},"completion_tokens":3}}', frontend, request)
        Curl.finish_request(request, frontend)
        assert.is_true(vim.wait(1000, function() return saved ~= nil and badge ~= nil and #trace.messages == 1 end))
        assert.same({ 15, "demo", "sglang" }, badge)
        assert.equals("[agents] out@100tok/s", require("ask-openai.perf").get_recent_stats())
        assert.is_truthy(text:find("cached: 10 | in: 2 | out: 3 @ 100 tok/s", 1, true), text)
        assert.equals("OK", trace.messages[1].content)
        assert.equals(12, saved[#saved].metadata.response.usage.prompt_tokens)
    end)
end)
