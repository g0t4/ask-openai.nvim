-- Producer/consumer lag bench: is the token SOURCE outrunning the UI?
--
-- Tokens "arrive" from a libuv timer at a fixed rate (open-loop, like an SSE
-- stream from the network). Each arrival records arrived_at on the uv thread,
-- hops onto the main loop (vim.schedule, like the real SSE handler) and runs
-- the viewer update. We measure per token:
--   lag     = handler_start - arrived_at  (total queueing delay: what the user feels)
--   service = time the viewer update itself takes
-- If service > arrival interval, the backlog grows and lag climbs: the
-- "starts fast, then gets laggy" feeling.
--
-- Phases run SEQUENTIALLY. Env:
--   TOTAL (2500), ARRIVAL_MS (20 => 50 tok/s), PHASE (real|dummy|all),
--   FOLD_MANUAL=1 (real phase: foldmethod=manual to test the fix hypothesis)
local HOME = os.getenv("HOME")
package.path = vim.fn.getcwd() .. "/lua/?.lua;" .. vim.fn.getcwd() .. "/lua/?/init.lua;" .. package.path
package.path = package.path .. ";" .. HOME .. "/repos/github/g0t4/devtools.nvim/lua/?.lua;"

local TOTAL = tonumber(os.getenv("TOTAL")) or 2500
local ARRIVAL_MS = tonumber(os.getenv("ARRIVAL_MS")) or 20
local PHASE = os.getenv("PHASE") or "all"
-- FOLDMETHOD: "auto" (leave whatever window.lua sets - now manual) | "manual" | "expr"
local FOLDMETHOD = os.getenv("FOLDMETHOD") or "auto"
-- FOLDS_EVERY: add a fold=true mark every N lines (exercises manual fold reapply)
local FOLDS_EVERY = tonumber(os.getenv("FOLDS_EVERY")) or 0

local AgentWindow = require("ask-openai.agents.viewer.window")
local LinesBuilder = require("ask-openai.agents.viewer.lines_builder")
local HLGroups = require("ask-openai.hlgroups")
local ns_id = vim.api.nvim_create_namespace("lag_bench")

local LINE = "0000 the quick brown fox jumps over the lazy dog while the rain falls gently on the pavement outside the old library"

local function build_turn_builder(accumulated)
    local builder = LinesBuilder:new(ns_id)
    for i, line in ipairs(accumulated) do
        builder:append_text(line)
        if i % 25 == 0 or i == #accumulated then
            table.insert(builder.marks, {
                start_line_base0 = math.max(0, i - 25), start_col_base0 = 0,
                end_line_base0 = i, end_col_base0 = 0,
                hl_group = HLGroups.ASSISTANT,
            })
        end
        if FOLDS_EVERY > 0 and i % FOLDS_EVERY == 0 then
            table.insert(builder.marks, {
                start_line_base0 = i - FOLDS_EVERY, start_col_base0 = 0,
                end_line_base0 = i, end_col_base0 = 0,
                hl_group = HLGroups.ASSISTANT,
                fold = true,
            })
        end
    end
    return builder
end

local ALL_LINES = {}

local function report(label, note, started_at, lags, services, phase_on_done)
    local total_ms = (vim.uv.hrtime() - started_at) / 1e6
    print(string.format("\n== %s: %d tokens ==\n   %s", label, TOTAL, note
        or string.format("arrival every %dms (%.0f tok/s)", ARRIVAL_MS, 1000 / ARRIVAL_MS)))
    print(string.format("total wall: %.1f ms | tokens: %d | folds_every: %d", total_ms, #services, FOLDS_EVERY))
    local function bucket_stats(from, to, name)
        local lag_sum, svc_sum, lag_max, n = 0, 0, 0, 0
        for i = from, to do
            if lags[i] then
                lag_sum = lag_sum + lags[i]
                svc_sum = svc_sum + services[i]
                if lags[i] > lag_max then lag_max = lags[i] end
                n = n + 1
            end
        end
        if n == 0 then return end
        print(string.format("  %-12s lag avg %8.2f ms (max %8.2f) | service avg %8.2f ms",
            name, lag_sum / n, lag_max, svc_sum / n))
    end
    local q = math.max(1, math.floor(TOTAL / 4))
    bucket_stats(1, q, "first 25%")
    bucket_stats(q + 1, q * 2, "25-50%")
    bucket_stats(q * 2 + 1, q * 3, "50-75%")
    bucket_stats(q * 3 + 1, TOTAL, "last 25%")
    phase_on_done()
end

---@param label string
---@param service fun(token_base1: integer, accumulated: string[])
---@param phase_on_done fun()
local function run_open_loop(label, service, phase_on_done)
    local accumulated = {}
    ---@type number[]
    local lags, services = {}, {}
    local scheduled_count, processed = 0, 0
    local started_at = vim.uv.hrtime()

    local function report()
        report(label, FOLD_MANUAL and "foldmethod=manual variant" or nil,
            started_at, lags, services, phase_on_done)
    end

    local timer = vim.loop.new_timer()
    timer:start(0, ARRIVAL_MS, function()
        -- runs on the libuv thread: stamp arrival time BEFORE any scheduling
        local arrived_at = vim.uv.hrtime()
        vim.schedule(function()
            scheduled_count = scheduled_count + 1
            if scheduled_count > TOTAL then
                timer:stop()
                timer:close()
                report()
                return
            end
            local token_base1 = scheduled_count
            accumulated[token_base1] = string.format("%04d %s", token_base1, LINE)
            vim.schedule(function()
                local handler_start = vim.uv.hrtime()
                local t0 = handler_start
                service(token_base1, accumulated)
                services[#services + 1] = (vim.uv.hrtime() - t0) / 1e6
                lags[#lags + 1] = (handler_start - arrived_at) / 1e6
                processed = processed + 1
            end)
        end)
    end)
end

local function apply_foldmethod_override(window)
    if FOLDMETHOD == "manual" then
        vim.wo[window.window_id].foldmethod = "manual"
    elseif FOLDMETHOD == "expr" then
        _G.BenchFolding = function() return "0" end
        vim.wo[window.window_id].foldmethod = "expr"
        vim.wo[window.window_id].foldexpr = "v:lua.BenchFolding()"
    end
end

local function run_real(next_phase)
    local window = AgentWindow.new()
    window:open()
    apply_foldmethod_override(window)
    run_open_loop("REAL AgentWindow path" .. (FOLDMETHOD ~= "auto" and (" [foldmethod=" .. FOLDMETHOD .. "]") or " [foldmethod=" .. (vim.wo[window.window_id].foldmethod or "?") .. "]"), function(_, accumulated)
        local builder = build_turn_builder(accumulated)
        window:buffer():replace_with_styled_lines_after(0, builder)
    end, function()
        pcall(window.close, window)
        next_phase()
    end)
end

local function run_dummy(next_phase)
    local dummy = vim.api.nvim_create_buf(false, true)
    run_open_loop("DUMMY plain buffer (append via set_lines)", function(_, accumulated)
        local count = vim.api.nvim_buf_line_count(dummy)
        vim.api.nvim_buf_set_lines(dummy, count, count, false, { accumulated[#accumulated] })
    end, function()
        pcall(vim.api.nvim_buf_delete, dummy, { force = true })
        next_phase()
    end)
end

--- Flood phase: the source delivers ALL tokens instantly (every handler is
--- queued at t0). lag = how far behind the display falls = backlog of work
--- the source produced faster than the UI could render. This is the upper
--- bound of "is the source writing faster than the buffer can display?".
local function run_flood(label, render, phase_on_done)
    local lags, services = {}, {}
    local processed = 0
    local started_at = vim.uv.hrtime()
    for i = 1, TOTAL do
        vim.schedule(function()
            local handler_start = vim.uv.hrtime()
            local t0 = handler_start
            render(i)
            services[i] = (vim.uv.hrtime() - t0) / 1e6
            lags[i] = (handler_start - started_at) / 1e6
            processed = processed + 1
            if processed == TOTAL then
                report(label, "FLOOD: all tokens delivered instantly; lag = display backlog",
                    started_at, lags, services, phase_on_done)
            end
        end)
    end
end

---@type table|nil
local flood_window

local function flood_render_real(i)
    local window = flood_window
    local builder = LinesBuilder:new(ns_id)
    for j = 1, i do
        builder:append_text(ALL_LINES[j])
        if j % 25 == 0 or j == i then
            table.insert(builder.marks, {
                start_line_base0 = math.max(0, j - 25), start_col_base0 = 0,
                end_line_base0 = j, end_col_base0 = 0,
                hl_group = HLGroups.ASSISTANT,
            })
        end
        if FOLDS_EVERY > 0 and j % FOLDS_EVERY == 0 then
            table.insert(builder.marks, {
                start_line_base0 = j - FOLDS_EVERY, start_col_base0 = 0,
                end_line_base0 = j, end_col_base0 = 0,
                hl_group = HLGroups.ASSISTANT,
                fold = true,
            })
        end
    end
    window:buffer():replace_with_styled_lines_after(0, builder)
end

local function run_flood_phase(kind, phase_on_done)
    for i = 1, TOTAL do
        ALL_LINES[i] = string.format("%04d %s", i, LINE)
    end
    if kind == "dummy" then
        local dummy = vim.api.nvim_create_buf(false, true)
        run_flood("DUMMY plain buffer (append)", function(i)
            local count = vim.api.nvim_buf_line_count(dummy)
            vim.api.nvim_buf_set_lines(dummy, count, count, false, { ALL_LINES[i] })
        end, function()
            pcall(vim.api.nvim_buf_delete, dummy, { force = true })
            phase_on_done()
        end)
    else
        flood_window = AgentWindow.new()
        flood_window:open()
        apply_foldmethod_override(flood_window)
        run_flood("REAL AgentWindow path" .. (FOLDMETHOD ~= "auto" and (" [foldmethod=" .. FOLDMETHOD .. "]") or " [foldmethod=" .. (vim.wo[flood_window.window_id].foldmethod or "?") .. "]"),
            flood_render_real, function()
                pcall(flood_window.close, flood_window)
                phase_on_done()
            end)
    end
end

local function finish_all()
    print("LAG BENCH DONE")
    vim.cmd("qa!")
end

if PHASE == "flood" or PHASE == "flood_manual" then
    run_flood_phase("real", finish_all)
elseif PHASE == "flood_dummy" then
    run_flood_phase("dummy", finish_all)
elseif PHASE == "real" then
    run_real(finish_all)
elseif PHASE == "dummy" then
    run_dummy(finish_all)
else -- all
    run_real(function()
        run_dummy(function()
            run_flood_phase("real", finish_all)
        end)
    end)
end
