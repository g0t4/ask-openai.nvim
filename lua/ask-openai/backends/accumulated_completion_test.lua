require("ask-openai.helpers.test_setup").modify_package_path()
local AccumulatedCompletion = require("ask-openai.backends.accumulated_completion")
local SSEWrapped = require("ask-openai.backends.sse_wrapped")
local Curl = require("ask-openai.backends.curl")

local function emit(sse_json)
    local raw = vim.json.decode(sse_json)
    return SSEWrapped.new(raw)
end

describe("AccumulatedCompletion", function()
    it("accumulates raw completion content across SSEs", function()
        local accum = AccumulatedCompletion.new()
        accum:add_sse(emit('{"content":"Hello"}'))
        accum:add_sse(emit('{"content":" world"}'))
        assert.equals("Hello world", accum.content)
    end)

    it("accumulates chat delta content and finish_reason", function()
        local accum = AccumulatedCompletion.new()
        accum:add_sse(emit('{"choices":[{"delta":{"role":"assistant"}}]}'))
        accum:add_sse(emit('{"choices":[{"delta":{"content":"Hi"}}]}'))
        accum:add_sse(emit('{"choices":[{"delta":{"content":" there"}}]}'))
        accum:add_sse(emit('{"choices":[{"delta":{},"finish_reason":"stop"}]}'))
        assert.equals("assistant", accum.role)
        assert.equals("Hi there", accum.content)
        assert.equals("stop", accum.finish_reason)
    end)

    it("accumulates reasoning_content across SSEs (reasoning alias too)", function()
        local accum = AccumulatedCompletion.new()
        accum:add_sse(emit('{"choices":[{"delta":{"reasoning":"first "}}]}'))
        accum:add_sse(emit('{"choices":[{"delta":{"reasoning_content":"second"}}]}'))
        assert.equals("first second", accum.reasoning_content)
    end)

    it("applies metadata accumulation and sets done once timings are present", function()
        local accum = AccumulatedCompletion.new()
        accum:add_sse(emit('{"choices":[{"delta":{"content":"ok"}}]}'))
        assert.is_nil(accum.metadata.done)
        accum:add_sse(emit('{"timings":{"prompt_ms":1},"model":"m"}'))
        assert.is_true(accum.metadata.done)
        assert.equals("llama-server", accum.metadata.backend)
        assert.equals("m", accum.metadata.model)
    end)

    it("finalizes usage-only replies at EOF without inventing a backend", function()
        local accum = AccumulatedCompletion.new()
        accum:add_sse(emit('{"choices":[],"usage":{"prompt_tokens":12,"completion_tokens":3}}'))
        assert.is_true(accum:is_still_streaming())
        accum:finish()
        assert.is_true(accum:is_done_streaming())
        assert.is_not_nil(accum.metadata.finished_at)
        assert.is_nil(accum.metadata.backend)
        assert.equals(15, accum:stats().total_tokens)
    end)

    it("does not set finish_reason from empty content SSEs", function()
        local accum = AccumulatedCompletion.new()
        accum:add_sse(emit('{"timings":{"prompt_ms":1}}'))
        assert.is_nil(accum.finish_reason)
    end)

    it("Curl.on_one_data_value wires accumulation onto request.curl_accum", function()
        local request = { type = "", body = { messages = {} } }
        local frontend = {
            on_parsed_data_sse = function() end,
            explain_error = function() end,
            on_curl_exited_successfully = function() end,
        }
        Curl.on_one_data_value('{"choices":[{"delta":{"content":"a"}}]}', frontend, request)
        Curl.on_one_data_value('{"choices":[{"delta":{"content":"b"}}]}', frontend, request)
        assert.equals("ab", request.curl_accum.content)
        assert.is_not_nil(request.curl_accum)
    end)

    it("Curl.on_one_data_value accumulates raw completions across two data values", function()
        local request = { type = "", body = { prompt = "p" } }
        local frontend = {
            on_parsed_data_sse = function() end,
            explain_error = function() end,
            on_curl_exited_successfully = function() end,
        }
        Curl.on_one_data_value('{"content":"x"}', frontend, request)
        Curl.on_one_data_value('{"content":"y"}', frontend, request)
        assert.equals("xy", request.curl_accum.content)
    end)

    it("flags completion type as raw and chat", function()
        local raw_accum = AccumulatedCompletion.new()
        raw_accum:add_sse(emit('{"content":"hi"}'))
        assert.equals("raw", raw_accum.completion_type)

        local chat_accum = AccumulatedCompletion.new()
        chat_accum:add_sse(emit('{"choices":[{"delta":{"content":"hi"}}]}'))
        assert.equals("chat", chat_accum.completion_type)
    end)

    it("warns but keeps the original type when later SSEs signal a different type", function()
        local accum = AccumulatedCompletion.new()
        accum:add_sse(emit('{"content":"hi"}'))
        accum:add_sse(emit('{"choices":[{"delta":{"content":"x"}}]}'))
        assert.equals("raw", accum.completion_type)

        local accum2 = AccumulatedCompletion.new()
        accum2:add_sse(emit('{"choices":[{"delta":{"content":"hi"}}]}'))
        accum2:add_sse(emit('{"content":"x"}'))
        assert.equals("chat", accum2.completion_type)
    end)

    it("does not set completion_type from metadata-only SSEs", function()
        local accum = AccumulatedCompletion.new()
        accum:add_sse(emit('{"timings":{"prompt_ms":1}}'))
        assert.is_nil(accum.completion_type)
    end)
end)
