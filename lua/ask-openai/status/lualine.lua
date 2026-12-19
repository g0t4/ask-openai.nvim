local config = require("ask-openai.config")
local discovery = require("ask-openai.backends.discovery")
local local_share = require('ask-openai.config.local_share')
local perf = require("ask-openai.perf")
local human = require('devtools.humanize')
local mcp_tools = require('ask-openai.tools.mcp')

---@class lualine
---@field last_fim_stats CompletionStats|nil
local M = {}
local totals = { prompt_tokens = 0, predicted_tokens = 0 }

-- Count once at successful completion, never when re-reading or rendering stats.
function M.record_fim_stats(stats)
    M.last_fim_stats = stats
    if not stats then return end
    totals.prompt_tokens = totals.prompt_tokens + (stats.input.uncached_tokens or 0)
    totals.predicted_tokens = totals.predicted_tokens + (stats.output.tokens or 0)
end

local LEVEL_ICONS = {
    trace = "∙", -- or "…" / "⋯" / "·"
    debug = "",
    info  = "",
    warn  = "",
    error = "",
}

local function actual_model_abbreviation_for_config_model(config_model)
    local entry = discovery.get(config.get_base_url(config_model))
    return entry.actual_model_abbreviation or ""
end

function M.lualine_components()
    -- FYI this is an example, copy and modify it to your liking!
    -- reference: "󰼇" "󰼈"
    --  ''            󰨰   (test/debug)
    --  󰵉  󱐎  󰵕  search axis/arrow
    --     󰕡 (search vector)

    local enabled_color = function()
        local fg_color = ''
        if not local_share.are_predictions_enabled() then
            fg_color = '#333333'
        end
        return { fg = fg_color }
    end

    -- * MCP indicator (separate component for per-segment coloring)
    --   Uses 5 dots to make the state more visible at a glance.
    --   Ready:     ●●●●● (green filled dots)
    --   Not ready: ○○○○○ (red hollow dots)
    local mcp_dot_color = function()
        local is_ready = mcp_tools.ready
        return { fg = is_ready and '#50fa7b' or '#ff5555' } -- green or red
    end

    local primary = {
        function()
            local icons = { '[' }

            -- * Show recent performance stats from most recently used frontend
            local recent_stats = perf.get_recent_stats()
            if recent_stats and recent_stats ~= "" then
                table.insert(icons, recent_stats)
            end

            if local_share.are_notify_stats_enabled() then
                table.insert(icons, '󰍨')
            end
            if local_share.is_rag_enabled() then
                table.insert(icons, '󰵉')
            end

            -- * FIM status
            local level = local_share.get_predictions_reasoning_level():upper()
            local fim_status = "p/" .. actual_model_abbreviation_for_config_model(local_share.get_predictions_model()) .. level:sub(1, 1)
            table.insert(icons, fim_status)

            -- * rewrite status
            -- btw gray out on rewrite level does not mean it is disabled, it will still work fine even when FIM is disabled
            local rewrite_actual_model_abbreviation = actual_model_abbreviation_for_config_model(local_share.get_rewrite_model())
            local level = local_share.get_rewrite_reasoning_level():upper()
            local rewrite_status = "r/" .. rewrite_actual_model_abbreviation .. level:sub(1, 1)
            table.insert(icons, rewrite_status)

            -- * agents status
            local agents_actual_model_abbreviation = actual_model_abbreviation_for_config_model(local_share.get_agents_model())
            local level = local_share.get_agents_reasoning_level():upper()
            local agents_status = "a/" .. agents_actual_model_abbreviation .. level:sub(1, 1)
            table.insert(icons, agents_status)

            table.insert(icons, ']')

            if totals.prompt_tokens ~= 0 then
                -- FYI right now only predictions updates the counters so call it ptot until others use this
                local summary = string.format("ptot: %sin %sout",
                    human.count(totals.prompt_tokens),
                    human.count(totals.predicted_tokens)
                )
                table.insert(icons, summary)
            end

            return table.concat(icons, ' ')
        end,
        color = enabled_color,
        separator = nil,
        padding = 1 -- left/right padding (# chars)
    }

    local mcp_component = {
        function()
            local is_ready = mcp_tools.ready
            local dot_char = is_ready and '●' or '●●●●●●●●●●●●●●●●●●●●●●●●●●●'
            return dot_char
        end,
        color = mcp_dot_color,
        separator = { left = ' ', right = '' },
        padding = 0
    }

    -- TODO revisit multi component styling (i.e. color, padding, etc)
    return {
        primary,
        mcp_component,
    }
end

return M
