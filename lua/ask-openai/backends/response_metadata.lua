local log = require("devtools.logs.logger").universal()
local time = require("ask-openai.helpers.time")

-- Preserve server fields without translating their units or semantics.
local M = {}

---@param sse_wrapped table
---@param accumulated_message table
function M.accumulate_metadata(sse_wrapped, accumulated_message)
    local sse = sse_wrapped.sse_parsed
    -- TODO! 2026-11-27 move this into AccumulatedCompletion's builder
    -- FYI safe to assume timings are always present in our deployment standards
    --  so do not bother with finish_reason as a part of being "done"... b/c that always comes before timings anyways
    -- FYI model is on SSE level for sglang, llama-server and vllm

    -- ensure metadata exists
    accumulated_message.metadata = accumulated_message.metadata or {}
    metadata = accumulated_message.metadata

    -- * preserve fields
    for _, field in ipairs({ "timings", "usage", "metrics", "sglext", "backend", "model" }) do
        if sse[field] ~= nil then
            if metadata[field] ~= nil and metadata[field] ~= sse[field] then
                -- checking if value is new => we shouldn't ever see a different value per field and really shouldn't be seeing any field twice (in diff SSEs anyways)...
                --   we could see it twice if we call this copy() repeatedly
                log:error("YIKES message['" .. field .. "'] already set with: ", metadata[field], "will replace with:  ", sse[field])
            end
            metadata[field] = sse[field]
        end
    end

    if metadata.done ~= nil then
        return
    end

    -- * backend and done are determined by the presence of all timing fields
    --   this is a choice in how I configure backends to always expose timing
    --   and naturally timing comes at the end of a response :)
    local has_sglang_timings = (type(metadata.timings) == "table" and type(metadata.timings.choices) == "table")
    local has_llama_server_timings = type(metadata.timings) == "table" and metadata.timings.choices == nil
    local has_usage = type(metadata.usage) == "table"
    local has_sglext = type(metadata.sglext) == "table"
    local has_metrics = type(metadata.metrics) == "table"

    -- * ONLY set backend when done so I don't have to store done too
    if has_sglext and has_sglang_timings and has_usage then
        -- FYI must have sglext is enough (our extension)
        -- OR, timings.choices if we dont have our extension but our extension is going to be the deployment standard going forward so this is less important
        metadata.backend = "sglang"
        metadata.done = true
        metadata.finished_at = time.timestamp_utc_now()
    elseif has_metrics and has_usage then
        -- FYI system_fingerprint is redundant to check b/c metrics+usage tells us this
        -- and metadata.system_fingerprint and metadata.system_fingerprint:find("^vllm")
        metadata.backend = "vllm"
        metadata.done = true
        metadata.finished_at = time.timestamp_utc_now()
    elseif has_llama_server_timings and not has_sglext then
        metadata.backend = "llama-server"
        metadata.done = true
        metadata.finished_at = time.timestamp_utc_now()
    end
end

return M
