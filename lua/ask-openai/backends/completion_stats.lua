-- Mirror langchain_openai_compatible.stats. Raw reports remain intact for trace replay.
local M = {}

local function object(value)
    return type(value) == "table" and value or {}
end

local function number(n)
    if type(n) == "number" and n >= 0 and n < math.huge then return n end
end

local function count(n)
    if number(n) and n % 1 == 0 then return n end
end

local function ms(seconds)
    if number(seconds) then return seconds * 1000 end
end

local function rate(tokens, duration)
    if tokens and tokens > 0 and duration and duration > 0 then return tokens * 1000 / duration end
end

local function draft(proposed, accepted, fraction, length)
    proposed, accepted = count(proposed), count(accepted)
    fraction, length = number(fraction), number(length)
    if not (proposed or accepted or fraction or length) then return end
    if not fraction and proposed and proposed > 0 and accepted and accepted <= proposed then
        fraction = accepted / proposed
    end
    return { drafted_tokens = proposed, accepted_tokens = accepted,
        acceptance_rate = fraction, mean_accept_length = length }
end

---@class CompletionInputStats
---@field tokens? integer -- includes cached tokens
---@field cached_tokens? integer
---@field uncached_tokens? integer
---@field prefill_ms? number
---@field tokens_per_second? number
---@field estimated_tokens_per_second? number -- uncached tokens / TTFT, including scheduling

---@class CompletionDraftStats
---@field drafted_tokens? integer
---@field accepted_tokens? integer
---@field acceptance_rate? number -- fraction, not a percentage
---@field mean_accept_length? number

---@class CompletionOutputStats
---@field tokens? integer
---@field reasoning_tokens? integer
---@field non_reasoning_tokens? integer
---@field decode_ms? number
---@field mean_itl_ms? number
---@field tokens_per_second? number
---@field overall_tokens_per_second? number
---@field draft? CompletionDraftStats

---@class CompletionStats
---@field backend? string
---@field input CompletionInputStats
---@field output CompletionOutputStats
---@field time_to_first_token_ms? number
---@field queue_ms? number
---@field total_tokens? number

---@return CompletionStats?
function M.calculate(metadata)
    local m = object(metadata)
    local u, t, metrics = object(m.usage), object(m.timings), object(m.metrics)
    local prompt = object(u.prompt_tokens_details or u.input_token_details)
    local details = object(u.completion_tokens_details or u.output_token_details)
    local input = {
        tokens = count(u.prompt_tokens) or count(u.input_tokens),
        cached_tokens = count(prompt.cached_tokens) or count(prompt.cache_read),
    }
    local output = {
        tokens = count(u.completion_tokens) or count(u.output_tokens),
        reasoning_tokens = count(details.reasoning_tokens) or count(details.reasoning) or count(u.reasoning_tokens),
    }
    local stats = { input = input, output = output, backend = m.backend, total_tokens = count(u.total_tokens) }
    local after_first = false
    if type(t.choices) == "table" or type(m.sglext) == "table" then
        stats.backend = stats.backend or "sglang"
        -- Usage is request-wide. Never attach one choice's timing to multiple choices.
        local choices = object(t.choices)
        local c = object(choices[1])
        if #choices <= 1 and (not c.index or c.index == 0) then
            input.tokens = input.tokens or count(c.prompt_tokens)
            input.cached_tokens = input.cached_tokens or count(c.cached_tokens)
            output.tokens = output.tokens or count(c.completion_tokens)
            output.reasoning_tokens = output.reasoning_tokens or count(c.reasoning_tokens)
            stats.time_to_first_token_ms = ms(c.first_token_latency)
            stats.queue_ms = ms(c.queue_time)
            local elapsed = ms(c.e2e_latency)
            if elapsed and stats.time_to_first_token_ms and elapsed >= stats.time_to_first_token_ms then
                output.decode_ms = elapsed - stats.time_to_first_token_ms
            end
            if number(c.forward_entry_time) and number(c.prefill_finished_time) then
                input.prefill_ms = ms(c.prefill_finished_time - c.forward_entry_time)
            end
            output.overall_tokens_per_second = rate(output.tokens, elapsed)
            if number(c.decode_throughput) and c.decode_throughput > 0 then
                output.tokens_per_second = c.decode_throughput
                output.mean_itl_ms = 1000 / c.decode_throughput
            end
            local spec = object(object(m.sglext).spec_tokens_details)
            output.draft = draft(spec.spec_num_proposed_drafts or c.spec_num_proposed_drafts,
                spec.spec_num_correct_drafts or c.spec_num_correct_drafts,
                spec.spec_accept_rate or c.spec_accept_rate, spec.spec_accept_length or c.spec_accept_length)
            after_first = true
        end
    elseif next(metrics) then
        stats.backend = stats.backend or "vllm"
        stats.time_to_first_token_ms = number(metrics.time_to_first_token_ms)
        stats.queue_ms = number(metrics.queue_time_ms)
        output.decode_ms = number(metrics.generation_time_ms)
        output.mean_itl_ms = number(metrics.mean_itl_ms)
        output.overall_tokens_per_second = number(metrics.tokens_per_second)
        output.tokens_per_second = rate(1, output.mean_itl_ms)
        local spec = object(metrics.speculative_decoding)
        output.draft = draft(spec.num_draft_tokens, spec.num_accepted_draft_tokens,
            spec.draft_acceptance_rate, spec.mean_acceptance_length)
        after_first = true
    elseif next(t) then
        stats.backend = stats.backend or "llama-server"
        -- llama-server and Muse report only newly evaluated input in prompt_n.
        input.cached_tokens = input.cached_tokens or count(t.cache_n) or count(t.tokens_cached)
        input.uncached_tokens = count(t.prompt_n)
        if not input.tokens and input.uncached_tokens and input.cached_tokens then
            input.tokens = input.uncached_tokens + input.cached_tokens
        end
        output.tokens = output.tokens or count(t.predicted_n)
        input.prefill_ms, output.decode_ms = number(t.prompt_ms), number(t.predicted_ms)
        input.tokens_per_second = number(t.prompt_per_second)
        output.tokens_per_second = number(t.predicted_per_second)
        output.draft = draft(t.draft_n, t.draft_n_accepted)
    end

    if not input.uncached_tokens and input.tokens and input.cached_tokens then
        input.uncached_tokens = count(input.tokens - input.cached_tokens)
    end
    input.tokens_per_second = input.tokens_per_second or rate(input.uncached_tokens, input.prefill_ms)
    input.estimated_tokens_per_second = rate(input.uncached_tokens, stats.time_to_first_token_ms)
    if after_first and output.tokens then
        output.tokens_per_second = output.tokens_per_second or rate(output.tokens - 1, output.decode_ms)
    end
    if output.tokens and output.reasoning_tokens then
        output.non_reasoning_tokens = count(output.tokens - output.reasoning_tokens)
    end
    if input.tokens and output.tokens then
        stats.total_tokens = stats.total_tokens or input.tokens + output.tokens
    end
    if next(input) or next(output) or stats.total_tokens or stats.time_to_first_token_ms or stats.queue_ms then
        return stats
    end
end

return M
