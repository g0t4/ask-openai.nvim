require("ask-openai.helpers.test_setup").modify_package_path()
require("ask-openai.backends.sse.parsers")
local AccumulatedCompletion = require("ask-openai.backends.accumulated_completion")
local SSEWrapped = require("ask-openai.backends.sse_wrapped")
local SSEDeltaWrapped = require("ask-openai.backends.sse_delta_wrapped")

describe("backend reasoning field normalization", function()
    local cases = {
        { name = "llama-server", delta = { reasoning_content = "thinking" }, expected = "thinking" },
        { name = "vLLM", delta = { reasoning = "thinking" }, expected = "thinking" },
        { name = "both fields", delta = { reasoning_content = "primary", reasoning = "fallback" }, expected = "primary" },
        { name = "empty primary", delta = { reasoning_content = "", reasoning = "fallback" }, expected = "" },
        { name = "missing fields", delta = {} },
    }
    for _, case in ipairs(cases) do
        it("normalizes " .. case.name .. " in the parser and accumulator", function()
            local choice = { index = 0, delta = vim.deepcopy(case.delta) }
            local sse = { choices = { choice } }
            local original = vim.deepcopy(sse)
            assert.equals(case.expected, SSEDeltaWrapped.new(choice.delta):reasoning())
            assert.equals(case.expected or "", parse_sse_v1_chat_completions(SSEWrapped.new(sse)).reasoning_content)
            assert.same(original, sse)
            local request = { curl_accum = AccumulatedCompletion.new() }
            request.curl_accum:add_sse(SSEWrapped.new({ choices = { vim.deepcopy(choice) } }))
            local message = request.curl_accum
            assert.equals(case.expected, message.reasoning_content)
            assert.is_nil(message.reasoning)
            assert.same(original, sse)
        end)
    end

    it("accumulates mixed field names once into reasoning_content", function()
        local request = { curl_accum = AccumulatedCompletion.new() }
        for _, delta in ipairs({ { reasoning = "first " },
            { reasoning_content = "second", reasoning = "duplicate" },
            { content = "answer" } }) do
            request.curl_accum:add_sse(SSEWrapped.new({ choices = { { index = 0, delta = delta } } }))
        end
        local message = request.curl_accum
        assert.equals("first second", message.reasoning_content)
        assert.equals("answer", message.content)
    end)

end)
