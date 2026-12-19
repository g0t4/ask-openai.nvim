-- Shared presentation for live completions, restored turns and FIM notifications.
local human = require("devtools.humanize")
local HL = require("ask-openai.hlgroups")
local M = {}

local function append(parts, text)
    if text then parts[#parts + 1] = text end
end

local function metric(parts, label, value, format)
    if value then append(parts, label .. string.format(format or "%d", value)) end
end

function M.speed(phase, compact)
    local rate = phase.tokens_per_second or phase.estimated_tokens_per_second
    if not rate or rate <= 0 then return end
    local prefix = phase.tokens_per_second and "" or "≈"
    if compact then return prefix .. human.format_num(rate, 0) .. "tok/s" end
    return prefix .. string.format("%.0f tok/s", rate)
end

local function phase_text(phase, is_input, compact)
    local n = phase.uncached_tokens or phase.tokens
    local speed = M.speed(phase, compact)
    if not n and not speed then return end
    local label = is_input and "in" or "out"
    if is_input and not phase.uncached_tokens and n then label = "in (includes cached)" end
    local text = compact and "" or (label .. ": ")
    if n then text = text .. (compact and human.comma_delimit(n) or tostring(n)) end
    if speed then text = text .. (n and (compact and "@" or " @ ") or "") .. speed end
    return text
end

function M.virtual_text(stats)
    local chunks = {}
    if not stats then return chunks end
    local input, output = stats.input, stats.output
    local function add(text, hl)
        chunks[#chunks + 1] = { text, hl }
    end
    local ingest = phase_text(input, true, true)
    if input.cached_tokens and input.cached_tokens > 0 and input.uncached_tokens then
        add(human.comma_delimit(input.cached_tokens) .. "cached", HL.STATS_CACHED)
        if ingest then add(" + ", HL.STATS_ARROW) end
    end
    if ingest then add(ingest, HL.STATS_PROMPT) end
    local predicted = phase_text(output, false, true)
    if predicted then
        if #chunks > 0 then add(" ⟶  ", HL.STATS_ARROW) end
        add(predicted, HL.STATS_PREDICTED)
    end
    if stats.time_to_first_token_ms then
        add(string.format("  TTFT %.1fms", stats.time_to_first_token_ms), HL.STATS_PROMPT)
    end
    return chunks
end

function M.lines(stats)
    if not stats then return {} end
    local input, output = stats.input, stats.output
    local counts, details, timing = {}, {}, {}
    metric(counts, "cached: ", input.cached_tokens)
    append(counts, phase_text(input, true, false))
    append(counts, phase_text(output, false, false))
    if output.reasoning_tokens and output.reasoning_tokens > 0 then
        metric(details, "reasoning: ", output.reasoning_tokens)
    end
    local draft = output.draft
    if draft then
        local proposed, accepted = draft.drafted_tokens, draft.accepted_tokens
        local text
        if proposed and accepted then
            text = string.format("%d/%d accepted", accepted, proposed)
        elseif proposed then
            text = string.format("%d proposed", proposed)
        end
        if draft.acceptance_rate then
            text = (text and text .. " @ " or "") .. string.format("%.1f%%", draft.acceptance_rate * 100)
        end
        if text then append(details, "draft: " .. text) end
        metric(details, "  mean acceptance length: ", draft.mean_accept_length, "%.2f")
    end
    metric(details, "decode: ", output.decode_ms, "%.1f ms")
    metric(details, "mean ITL: ", output.mean_itl_ms, "%.1f ms")
    metric(timing, "TTFT: ", stats.time_to_first_token_ms, "%.1f ms")
    if stats.queue_ms and stats.queue_ms >= 0.05 then metric(timing, "queue: ", stats.queue_ms, "%.1f ms") end
    local lines = {}
    if #counts > 0 then append(lines, table.concat(counts, " | ")) end
    for _, text in ipairs(details) do append(lines, "  " .. text) end
    if #timing > 0 then append(lines, table.concat(timing, " | ")) end
    return lines
end

function M.render(lines, stats)
    for _, text in ipairs(M.lines(stats)) do
        lines:append_styled_text(text, HL.CHAT_REASONING)
    end
end

return M
