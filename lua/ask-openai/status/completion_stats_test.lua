require("ask-openai.helpers.test_setup").modify_package_path()
local stats = require("ask-openai.backends.completion_stats")
local display = require("ask-openai.status.completion_stats")

local function format(metadata)
    return display.lines(stats.calculate(metadata))
end

describe("raw backend metadata statistics display", function()
    it("shows vLLM usage and metrics with their own labels and no fabricated prefill rate", function()
        local metadata = {
            usage = { prompt_tokens = 100, completion_tokens = 20, total_tokens = 120,
                prompt_tokens_details = { cached_tokens = 80 },
                completion_tokens_details = { reasoning_tokens = 10 } },
            metrics = { time_to_first_token_ms = 118.64, generation_time_ms = 52.29,
                queue_time_ms = 0.02, mean_itl_ms = 52.29, tokens_per_second = 11.7,
                speculative_decoding = { num_draft_tokens = 5, num_accepted_draft_tokens = 1,
                    draft_acceptance_rate = 0.2, mean_acceptance_length = 2 } },
        }
        local original = vim.deepcopy(metadata)
        local rendered = table.concat(format(metadata), "\n")
        for _, expected in ipairs({ "cached: 80", "in: 20", "out: 20", "reasoning: 10",
            "TTFT: 118.6 ms", "decode: 52.3 ms", "mean ITL: 52.3 ms",
            "draft: 1/5 accepted @ 20.0%", "mean acceptance length: 2.00" }) do
            assert.is_truthy(rendered:find(expected, 1, true), rendered)
        end
        assert.is_nil(rendered:find("queue:", 1, true))
        assert.is_truthy(rendered:find("\n  reasoning: 10", 1, true))
        assert.is_nil(rendered:find("prefill", 1, true))
        assert.equals(120, stats.calculate(metadata).total_tokens) -- cached is already included
        assert.same(original, metadata)
    end)

    it("keeps llama-server input and output rates and cache-count semantics", function()
        local metadata = { timings = { cache_n = 80, prompt_n = 20, predicted_n = 10,
            prompt_per_second = 500, predicted_per_second = 100, draft_n = 0, draft_n_accepted = 0 } }
        local text = table.concat(format(metadata), "\n")
        assert.is_truthy(text:find("in: 20 @ 500 tok/s", 1, true))
        assert.is_truthy(text:find("out: 10 @ 100 tok/s", 1, true))
        assert.is_nil(text:find("nan", 1, true))
        assert.equals(110, stats.calculate(metadata).total_tokens)
    end)

    it("shows usage without metrics and tolerates null and missing fields", function()
        local metadata = { usage = { prompt_tokens = 100, completion_tokens = 20,
            prompt_tokens_details = nil, completion_tokens_details = nil }, metrics = nil }
        assert.equals("in (includes cached): 100 | out: 20", table.concat(format(metadata), "\n"))
        assert.equals(120, stats.calculate(metadata).total_tokens)
        assert.same({}, format({ usage = nil, metrics = { time_to_first_token_ms = nil } }))
        assert.is_nil(stats.calculate({}))
    end)
    it("nests output details and hides zero or rounded-zero queue and reasoning", function()
        for _, queue in ipairs({ 0, 0.02, 1.25 }) do
            for _, reasoning in ipairs({ 0, 7 }) do
                local metadata = { usage = { completion_tokens = 20,
                    completion_tokens_details = { reasoning_tokens = reasoning } },
                    metrics = { queue_time_ms = queue, generation_time_ms = 50, mean_itl_ms = 2.5,
                        speculative_decoding = { num_draft_tokens = 10, num_accepted_draft_tokens = 5,
                            mean_acceptance_length = 2 } } }
                local original = vim.deepcopy(metadata)
                local text = table.concat(format(metadata), "\n")
                assert.equals(queue >= 0.05, text:find("queue:", 1, true) ~= nil)
                assert.equals(reasoning > 0, text:find("reasoning:", 1, true) ~= nil)
                if reasoning > 0 then assert.is_truthy(text:find("\n  reasoning: 7", 1, true)) end
                assert.is_truthy(text:find("\n  draft: 5/10 accepted @ 50.0%\n    mean acceptance length: 2.00", 1, true))
                assert.is_truthy(text:find("\n  decode: 50.0 ms\n  mean ITL: 2.5 ms", 1, true))
                assert.same(original, metadata)
            end
        end
    end)

    it("shows SGLang usage and speculative fields without inventing phase timings", function()
        local metadata = { usage = { prompt_tokens = 100, completion_tokens = 20, reasoning_tokens = 7,
            prompt_tokens_details = { cached_tokens = 80 } }, sglext = { spec_tokens_details = {
                spec_num_correct_drafts = 12, spec_num_proposed_drafts = 18,
                spec_accept_rate = 2/3, spec_accept_length = 8/3 } } }
        local text = table.concat(format(metadata), "\n")
        for _, expected in ipairs({ "in: 20", "out: 20", "reasoning: 7", "12/18 accepted @ 66.7%",
            "mean acceptance length: 2.67" }) do assert.is_truthy(text:find(expected, 1, true), text) end
        assert.is_nil(text:find("TTFT", 1, true))
        assert.is_nil(text:find("overall", 1, true))
        assert.equals(120, stats.calculate(metadata).total_tokens)
    end)

end)
