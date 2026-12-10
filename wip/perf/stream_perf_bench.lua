-- Quantify per-token streaming cost of the AgentWindow chat viewer.
--
-- Replicates what AgentsFrontend does on EVERY streamed token:
--   1. rebuild a LinesBuilder containing the whole accumulated turn
--   2. buffer():replace_with_styled_lines_after(turn_start, builder)
--      (which: filters folds, nvim_buf_set_lines over the whole turn,
--       clears + re-sets every extmark, scrolls to end)
--
-- Run headless from the repo root (or any worktree of it):
--   nvim --headless -u NONE -c 'luafile wip/perf/stream_perf_bench.lua' -c 'qa!'
--
-- Config via env vars:
--   TOTAL           tokens to stream (default 3000)
--   MODE            replace | append        (default replace)
--   FT              none | markdown         (default none; current code)
--   MARKS_EVERY     add 1 extmark per N lines (default 25; 0 = no extmarks)
--   BUCKET          bucket size in lines for the report (default 250)
--   BREAKDOWN       run phase-breakdown at final buffer size (default 1)
--   LABEL           string printed in the report header
local HOME = os.getenv("HOME")
package.path = vim.fn.getcwd() .. "/lua/?.lua;" .. vim.fn.getcwd() .. "/lua/?/init.lua;" .. package.path
package.path = package.path .. ";" .. HOME .. "/repos/github/g0t4/devtools.nvim/lua/?.lua;"

local TOTAL = tonumber(os.getenv("TOTAL")) or 3000
local MODE = os.getenv("MODE") or "replace"
local FT = os.getenv("FT") or "none"
local MARKS_EVERY = tonumber(os.getenv("MARKS_EVERY")) or 25
local BUCKET = tonumber(os.getenv("BUCKET")) or 250
local BREAKDOWN = os.getenv("BREAKDOWN") ~= "0"
local LABEL = os.getenv("LABEL") or (MODE .. " ft=" .. FT .. " marks_every=" .. MARKS_EVERY)

local LOREM = table.concat({
    "The quick brown fox jumps over the lazy dog while the rain falls gently on the pavement outside the old library.",
    "Every great journey begins with a single step, but the bravest begin with a single leap into the unknown darkness.",
    "She counted the seconds between lightning and thunder, each gap shrinking as the storm marched relentlessly closer.",
    "The algorithm churned through thousands of records, discarding noise and surfacing the one signal that mattered.",
    "In the quiet hours before dawn, the city hums a low melody that only the most patient listeners can ever hear.",
}, "\n")

local AgentWindow = require("ask-openai.agents.viewer.window")
local LinesBuilder = require("ask-openai.agents.viewer.lines_builder")
local HLGroups = require("ask-openai.hlgroups")

local window = AgentWindow.new()
window:open()
local buffer = window:buffer()
buffer:clear()
if FT ~= "none" then
    vim.bo[buffer.buffer_number].filetype = FT
end

local ns_id = vim.api.nvim_create_namespace("bench_stream")

---@return LinesBuilder  builder with all accumulated lines + periodic marks
local function build_turn_builder(accumulated)
    local builder = LinesBuilder:new(ns_id)
    for i, line in ipairs(accumulated) do
        builder:append_text(line)
        if MARKS_EVERY > 0 and (i % MARKS_EVERY == 0 or i == #accumulated) then
            -- style the tail block like a real assistant content block
            local start = math.max(1, i - MARKS_EVERY + 1)
            builder.turn_lines[#builder.turn_lines] = builder.turn_lines[#builder.turn_lines]
            -- attach mark spanning the last chunk
            table.insert(builder.marks, {
                start_line_base0 = start - 1,
                start_col_base0 = 0,
                end_line_base0 = i,
                end_col_base0 = 0,
                hl_group = HLGroups.ASSISTANT,
            })
        end
    end
    return builder
end

local accumulated = {}
---@type number[]  per-tick cost in ms (index = token #)
local samples = {}

local function stream()
    local started = vim.uv.hrtime()
    for token_base1 = 1, TOTAL do
        accumulated[token_base1] = string.format("%04d %s", token_base1,
            LOREM:match("^[^\n]+") or "filler line for benchmark")

        local t0 = vim.uv.hrtime()
        local builder = build_turn_builder(accumulated)
        if MODE == "replace" then
            buffer:replace_with_styled_lines_after(0, builder)
        else
            buffer:append_styled_lines(builder)
        end
        local t1 = vim.uv.hrtime()
        samples[token_base1] = (t1 - t0) / 1e6
    end
    return (vim.uv.hrtime() - started) / 1e6
end

local function percentile(sorted, p)
    if #sorted == 0 then return 0 end
    local idx = math.max(1, math.floor(#sorted * p))
    return sorted[idx]
end

local function report(total_ms)
    print(string.format("== stream perf bench: %s ==", LABEL))
    print(string.format("nvim %s | total=%d tokens | mode=%s ft=%s marks_every=%d",
        vim.version().major .. "." .. vim.version().minor .. "." .. vim.version().patch,
        TOTAL, MODE, FT, MARKS_EVERY))
    print(string.format("total wall time: %.1f ms  (avg %.3f ms/token => %.1f tok/s effective render throughput)",
        total_ms, total_ms / TOTAL, TOTAL / (total_ms / 1000)))

    print(string.format("\n%-16s %8s %8s %8s %8s", "lines_range", "avg_ms", "p50_ms", "p95_ms", "max_ms"))
    for bucket_start = 1, TOTAL, BUCKET do
        local bucket_end = math.min(TOTAL, bucket_start + BUCKET - 1)
        local bucket = {}
        for i = bucket_start, bucket_end do bucket[#bucket + 1] = samples[i] end
        table.sort(bucket)
        local sum = 0
        for _, v in ipairs(bucket) do sum = sum + v end
        print(string.format("%5d-%-10d %8.3f %8.3f %8.3f %8.3f",
            bucket_start, bucket_end,
            sum / #bucket,
            percentile(bucket, 0.50),
            percentile(bucket, 0.95),
            bucket[#bucket]))
    end

    -- growth factor: avg cost of last bucket vs first bucket
    local first, last = {}, {}
    for i = 1, math.min(BUCKET, TOTAL) do first[#first + 1] = samples[i] end
    for i = math.max(1, TOTAL - math.min(BUCKET, TOTAL) + 1), TOTAL do last[#last + 1] = samples[i] end
    local function avg(t) local s = 0 for _, v in ipairs(t) do s = s + v end return s / #t end
    print(string.format("\ngrowth: first %d tokens avg %.3f ms vs last avg %.3f ms => x%.1f slowdown",
        #first, avg(first), avg(last), avg(last) / math.max(0.0001, avg(first))))
end

local function breakdown()
    -- Isolate where the time goes at the final buffer size.
    local n = #accumulated
    local lines = vim.api.nvim_buf_get_lines(buffer.buffer_number, 0, -1, false)
    local bench_buf = vim.api.nvim_create_buf(false, true)

    local function time_it(label, iters, fn)
        collectgarbage("collect")
        local t0 = vim.uv.hrtime()
        for _ = 1, iters do fn() end
        local ms = (vim.uv.hrtime() - t0) / 1e6 / iters
        print(string.format("  %-28s %8.3f ms/op", label, ms))
    end

    print(string.format("\n== phase breakdown at %d lines (%d iters each) ==", n, 20))

    time_it("LinesBuilder rebuild", 20, function()
        local b = LinesBuilder:new(ns_id)
        for i = 1, n do b:append_text(lines[i]) end
    end)

    time_it("buf_set_lines whole turn", 20, function()
        vim.api.nvim_buf_set_lines(bench_buf, 0, -1, false, lines)
    end)

    local mark_ns = vim.api.nvim_create_namespace("bench_breakdown_marks")
    local n_marks = math.floor(n / MARKS_EVERY)
    time_it("extmark clear + set (" .. n_marks .. " marks)", 20, function()
        vim.api.nvim_buf_clear_namespace(bench_buf, mark_ns, 0, -1)
        for m = 0, n_marks - 1 do
            vim.api.nvim_buf_set_extmark(bench_buf, mark_ns, m * MARKS_EVERY, 0,
                { hl_group = HLGroups.ASSISTANT, end_line = (m + 1) * MARKS_EVERY, end_col = 0 })
        end
    end)

    time_it("scroll win cursor to end", 20, function()
        buffer:scroll_cursor_to_end_of_buffer()
    end)

    -- fold bookkeeping: filter + scan is O(folds); folds only exist if marks have fold=true
    print(string.format("  folds tracked: %d", #(buffer.folds or {})))

    vim.api.nvim_buf_delete(bench_buf, { force = true })
end

local total_ms = stream()
report(total_ms)
if BREAKDOWN then breakdown() end
print("BENCH DONE")
