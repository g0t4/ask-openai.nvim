require("ask-openai.helpers.test_setup").modify_package_path()
local config = require("ask-openai.config")
local lualine = require("ask-openai.status.lualine")
local stats = require("ask-openai.predictions.stats")
local AccumulatedCompletion = require("ask-openai.backends.accumulated_completion")
local SSE = require("ask-openai.backends.sse_wrapped")

describe("prediction stats", function()
    local enabled, notify, module = config.are_notify_stats_enabled, vim.notify, package.loaded.notify
    after_each(function()
        config.are_notify_stats_enabled, vim.notify, package.loaded.notify = enabled, notify, module
    end)

    it("shows SGLang rates and draft stats from separate events in FIM and lualine", function()
        local message
        vim.notify = function(text) message = text end
        package.loaded.notify = {}
        config.are_notify_stats_enabled = function() return true end
        local c = AccumulatedCompletion.new()
        c:add_sse(SSE.new({ sglext = { spec_tokens_details = { spec_num_proposed_drafts = 4,
            spec_num_correct_drafts = 3 } } }))
        c:add_sse(SSE.new({ timings = { choices = { { first_token_latency = 0.1, decode_throughput = 50 } } },
            usage = { prompt_tokens = 12, prompt_tokens_details = { cached_tokens = 2 }, completion_tokens = 6 } }))
        local perf = require("ask-openai.predictions.fim_performance"):new()
        stats.show_prediction_stats(c, perf)
        local status = require("ask-openai.perf").format_stats_for_lualine(perf)
        assert.equals("in@≈100tok/s out@50tok/s TTFT: 100ms", status)
        for _, expected in ipairs({ "in: 10 @ ≈100 tok/s", "out: 6 @ 50 tok/s", "3/4 accepted @ 75.0%" }) do
            assert.is_truthy(message:find(expected, 1, true), message)
        end
        assert.same(c:stats(), lualine.last_fim_stats)
    end)

    it("updates raw llama-server rates with notifications off and preserves truncation warnings", function()
        config.are_notify_stats_enabled = function() return false end
        local warning
        vim.notify = function(text) warning = text end
        local c = AccumulatedCompletion.new()
        c:add_sse(SSE.new({ content = "  ", truncated = true, generation_settings = { n_keep = 25 },
            timings = { prompt_n = 10, cache_n = 8, predicted_n = 3, predicted_per_second = 60 } }))
        stats.show_prediction_stats(c)
        assert.is_truthy(warning:find("n_keep = 25", 1, true))
        assert.equals(8, lualine.last_fim_stats.input.cached_tokens)
        assert.equals(60, lualine.last_fim_stats.output.tokens_per_second)
    end)
end)
