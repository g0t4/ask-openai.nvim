--- Focus tracking is now owned by devtools.instances (which combines
--- discovery + focus + targeting). This module is a thin compatibility
--- wrapper so the Stream Deck integration can still trigger it.
local M = {}

function M.setup()
    require("devtools.instances").setup()
end

return M
