local time = require("ask-openai.helpers.time")

-- Preserve server fields without translating their units or semantics.
local M = {}

---@param sse_wrapped table
---@param accumulated_message table
function M.accumulate_metadata(sse_wrapped, accumulated_message)
    local sse = sse_wrapped.sse_parsed
    -- finish_reason can precede usage and timings. The transport finalizes
    -- incomplete or usage-only reports at EOF via AccumulatedCompletion:finish().
    -- ensure metadata exists
    accumulated_message.metadata = accumulated_message.metadata or {}
    local metadata = accumulated_message.metadata

    -- * preserve fields
    for _, field in ipairs({ "timings", "usage", "metrics", "sglext", "backend", "model" }) do
        if sse[field] ~= nil then
            -- Usage reports can be cumulative snapshots. The newest snapshot wins.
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

    -- Always run inference, even when the first chunk already declared a backend.
    -- A match also signals that the final stats arrived so we can set done and finished_at.
    local inferred
    if has_sglext and has_sglang_timings and has_usage then
        inferred = "sglang"
    elseif has_metrics and has_usage then
        inferred = "vllm"
    elseif has_llama_server_timings and not has_sglext then
        -- muse-inference sends the same flat timings. It relies on this branch to
        -- finish the stream while keeping its explicit metadata.backend below.
        inferred = "llama-server"
    end
    if inferred then
        metadata.backend = metadata.backend or inferred
        metadata.done = true
        metadata.finished_at = time.timestamp_utc_now()
    end
end

return M
