local log = require("devtools.logs.logger").universal()
local perf = require("devtools.performance")
local display = require("ask-openai.status.completion_stats")

--- Registry for tracking performance objects across all frontends
--- and determining the most recently used frontend
local M = {}

--- The type of the most recently used frontend
---@type string|nil
M.last_used_type = nil

--- The most recent performance object by type
---@type table<string, any>
M.latest_by_type = {}

--- Register a performance object with a type identifier
--- @param type string - The frontend type (e.g., "predictions", "rewrite", "agents")
--- @param perf any - The performance object to register
function M.register(type, perf)
    if not type or not perf then
        error("register requires type and perf arguments")
    end

    -- Add type field to performance object for identification
    perf.type = type

    -- Update latest by type (most recent wins)
    M.latest_by_type[type] = perf

    -- Update last used type
    M.last_used_type = type

    log:trace("PerformanceRegistry registered type=" .. type)
end

--- Get the most recent performance object for a specific type
--- @param type string
---@return any|nil
function M.get_latest(type)
    return M.latest_by_type[type]
end

--- Get the most recently used performance object (across all types)
---@return any|nil
function M.get_most_recent()
    if not M.last_used_type then
        return nil
    end
    return M.latest_by_type[M.last_used_type]
end

--- Format performance stats for display in lualine
--- @param perf any - The performance object
---@return string
function M.format_stats_for_lualine(perf)
    if not perf then
        return ""
    end

    local parts = {}

    local stats = perf.stats
    if stats then
        local ingest = display.speed(stats.input, true)
        local decode = display.speed(stats.output, true)
        if ingest then table.insert(parts, "in@" .. ingest) end
        if decode then table.insert(parts, "out@" .. decode) end
    end

    -- Add RAG time if available
    if perf.rag_duration_ms ~= nil and perf.rag_duration_ms > 0 then
        table.insert(parts, string.format("RAG: %.0fms", perf.rag_duration_ms))
    end

    -- Add TTFT if available
    local ttft = perf.time_to_first_token_ms or (stats and stats.time_to_first_token_ms)
    if ttft and ttft > 0 then
        table.insert(parts, string.format("TTFT: %.0fms", ttft))
    end

    -- Add total time if available
    if perf.total_duration_ms ~= nil and perf.total_duration_ms > 0 then
        table.insert(parts, string.format("%.0fms", perf.total_duration_ms))
    end

    return table.concat(parts, " ")
end

--- Format the most recent stats for lualine display
---@return string
function M.get_recent_stats()
    local perf = M.get_most_recent()
    if not perf then
        return ""
    end

    local type_label = perf.type or "unknown"
    local formatted = M.format_stats_for_lualine(perf)

    if not formatted or formatted == "" then
        return ""
    end

    -- Return with type prefix for clarity
    return string.format("[%s] %s", type_label, formatted)
end

M.get_time_in_ns = perf.get_time_in_ns

return M
