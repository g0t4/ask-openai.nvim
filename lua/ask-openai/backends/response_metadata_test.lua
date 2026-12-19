require("ask-openai.helpers.test_setup").modify_package_path()
local metadata = require("ask-openai.backends.response_metadata")
local SSEWrapped = require("ask-openai.backends.sse_wrapped")

describe("verbatim response metadata", function()
    it("marks Muse finished only when flat timings arrive and preserves its backend", function()
        local saved = {}
        metadata.accumulate_metadata(SSEWrapped.new({ choices = {}, backend = "muse-inference" }), saved)
        assert.is_nil(saved.metadata.done)
        assert.is_nil(saved.metadata.finished_at)
        local final = SSEWrapped.new({ choices = {}, timings = { prompt_n = 3 }, usage = { prompt_tokens = 3 } })
        metadata.accumulate_metadata(final, saved)
        assert.is_true(saved.metadata.done)
        assert.is_not_nil(saved.metadata.finished_at)
        assert.equals("muse-inference", saved.metadata.backend)

        local legacy = {}
        metadata.accumulate_metadata(final, legacy)
        assert.equals("llama-server", legacy.metadata.backend)
    end)

    it("merges SGLang's extension and usage chunks without mutating either", function()
        local sse_with_sglext = {
            choices = {},
            sglext = {
                spec_tokens_details = {
                    spec_num_correct_drafts = 12,
                    spec_num_proposed_drafts = 18,
                    spec_accept_rate = 2 / 3,
                    spec_accept_length = 8 / 3
                }
            }
        }
        local sse_with_timings_choices_and_usage = {
            choices = {},
            timings = {
                choices = {
                    -- TODO do I need to set anything here?
                }
            },
            usage = {
                prompt_tokens = 14,
                completion_tokens = 16,
                reasoning_tokens = 9,
                prompt_tokens_details = { cached_tokens = 4 }
            }
        }
        local messages = { { role = "assistant", content = "OK" } }
        local saved = {}
        --
        -- accumulate across all SSEs
        -- FYI real order per testing
        -- FYI finish_reason is on SSE before the next two
        metadata.accumulate_metadata(SSEWrapped.new(sse_with_sglext), saved) -- then an SSE with sglext
        metadata.accumulate_metadata(SSEWrapped.new(sse_with_timings_choices_and_usage), saved) -- last, usage+timings.choices SSE
        --
        assert.equals("sglang", saved.metadata.backend)
        assert.equals(true, saved.metadata.done)
        assert.not_nil(saved.metadata.finished_at)
        assert.equals(12, saved.metadata.sglext.spec_tokens_details.spec_num_correct_drafts)
    end)
end)

describe("usage-triggered trace logging", function()
    local logger, original_save
    before_each(function()
        logger = require("ask-openai.logs.completion_logger")
        original_save = logger.save_records
    end)
    after_each(function()
        logger.save_records = original_save
    end)

    it("saves accumulated content and verbatim usage/metrics without timings", function()
        local saved
        logger.save_records = function(_, _, records)
            saved = { records = records }
        end
        local request = { body = { messages = {} } }
        local AccumulatedCompletion = require("ask-openai.backends.accumulated_completion")
        local accum = AccumulatedCompletion.new()
        request.curl_accum = accum
        local function emit(sse)
            local SSEWrapped = require("ask-openai.backends.sse_wrapped")
            local sse_wrapped = SSEWrapped.new(sse)
            accum:add_sse(sse_wrapped)
            logger.log_sse_to_request(request, {})
        end
        emit({ choices = { { delta = { role = "assistant", reasoning = "first " } } } })
        emit({ choices = { { delta = { reasoning_content = nil, reasoning = "second" } } } })
        emit({ choices = { { delta = { content = "OK" } } }, usage = nil })
        emit({ choices = { { delta = {}, finish_reason = "stop" } } })
        assert.is_nil(saved)
        local final = { choices = {}, usage = { total_tokens = 8 }, metrics = { tokens_per_second = 11.7 } }
        emit(final)
        assert.is_true(vim.wait(1000, function() return saved ~= nil end, 10))
        local assistant_record = saved.records[1]
        assert.equals("OK", assistant_record.message.content)
        assert.equals("first second", assistant_record.message.reasoning_content)
        assert.equals("stop", assistant_record.message.finish_reason)
        assert.same(final.usage, assistant_record.metadata.response.usage)
        assert.same(final.metrics, assistant_record.metadata.response.metrics)
    end)
end)
