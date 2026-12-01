local uv = vim.uv

local M = {}

---@return string
function M.timestamp_utc_now()
    -- equivalent to python:
    --   from datetime import datetime, UTC
    --   datetime.now(UTC).isoformat()
    local seconds, microseconds = uv.gettimeofday()
    return os.date("!%Y-%m-%dT%H:%M:%S", seconds) .. string.format(".%06d+00:00", microseconds)
end

return M
