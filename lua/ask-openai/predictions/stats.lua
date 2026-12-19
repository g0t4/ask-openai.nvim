local config = require("ask-openai.config")
local display = require("ask-openai.status.completion_stats")
local lualine = require("ask-openai.status.lualine")

local M = {}

---@param completion AccumulatedCompletion
---@param perf FIMPerformance?
function M.show_prediction_stats(completion, perf)
    local stats = completion:stats()
    if perf then perf.stats = stats end
    lualine.record_fim_stats(stats)
    local gen = completion.generation_settings or {}
    if completion.truncated then
        local warning = { "FIM Input Truncated!!!" }
        for _, key in ipairs({ "n_keep", "n_discard" }) do
            if gen[key] then table.insert(warning, key .. " = " .. gen[key]) end
        end
        if stats and stats.input.uncached_tokens then
            table.insert(warning, "input tokens = " .. stats.input.uncached_tokens)
        end
        vim.notify(table.concat(warning, "\n"), vim.log.levels.WARN)
    end
    if not stats or not config.are_notify_stats_enabled() then return end

    local messages = display.lines(stats)
    for _, key in ipairs({ "temperature", "top_p", "max_tokens" }) do
        if type(gen[key]) == "number" then table.insert(messages, key .. ": " .. gen[key]) end
    end

    -- * timing
    if perf ~= nil then
        table.insert(messages, "\n")
        if perf.rag_duration_ms ~= nil then
            table.insert(messages, "RAG: " .. perf.rag_duration_ms .. " ms")
        end
        if perf.time_to_first_token_ms ~= nil then
            table.insert(messages, "Client TTFT: " .. perf.time_to_first_token_ms .. " ms")
        end
        if perf:TTFT_minus_RAG_ms() ~= nil then
            table.insert(messages, "  w/o RAG: " .. perf:TTFT_minus_RAG_ms() .. " ms")
        end
        if perf.total_duration_ms ~= nil then
            table.insert(messages, "Total: " .. perf.total_duration_ms .. " ms")
        end
    end

    local message = table.concat(messages, "\n")

    local ok, notify = pcall(require, "notify")
    if ok and notify.dismiss then
        -- if using nvim-notify, then clear prior notifications
        notify.dismiss({ pending = true, silent = true })
    end
    vim.notify(message, vim.log.levels.INFO, { title = "FIM Stats" })
end

return M
