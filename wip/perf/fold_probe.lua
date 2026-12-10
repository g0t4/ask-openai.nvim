local HOME = os.getenv("HOME")
package.path = vim.fn.getcwd() .. "/lua/?.lua;" .. vim.fn.getcwd() .. "/lua/?/init.lua;" .. package.path
package.path = package.path .. ";" .. HOME .. "/repos/github/g0t4/devtools.nvim/lua/?.lua;"

local AgentWindow = require("ask-openai.agents.viewer.window")
local SIZE = 3000
local LINE = "0000 the quick brown fox jumps over the lazy dog while the rain falls gently on the pavement outside the old library"

local window = AgentWindow.new()
window:open()
local bufnr = window:buffer().buffer_number
local winid = window.window_id

local lines = {}
for i = 1, SIZE do lines[i] = string.format("%04d %s", i, LINE) end

local function set_time(label)
    collectgarbage("collect")
    local t0 = vim.uv.hrtime()
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    local ms = (vim.uv.hrtime() - t0) / 1e6
    print(string.format("  %-40s %8.3f ms", label, ms))
end

print(string.format("== set_lines(%d lines) on displayed buffer under different settings ==", SIZE))
vim.print({ foldmethod = vim.wo[winid].foldmethod, foldenable = vim.wo[winid].foldenable, wrap = vim.wo[winid].wrap })
set_time("as-is (foldmethod=expr, foldenable, wrap)")
vim.wo[winid].foldenable = false
set_time("foldenable=false")
vim.wo[winid].foldenable = true
vim.wo[winid].foldmethod = "manual"
set_time("foldmethod=manual")
vim.wo[winid].foldmethod = "expr"
vim.wo[winid].wrap = false
set_time("wrap=false (foldexpr on)")
vim.wo[winid].wrap = true
vim.wo[winid].foldmethod = "manual"
vim.wo[winid].wrap = false
set_time("manual + nowrap")

-- count foldexpr evaluations during one set_lines
vim.wo[winid].foldmethod = "expr"
local eval_count = 0
_G.CountedFolding = function()
    eval_count = eval_count + 1
    return "0"
end
vim.wo[winid].foldexpr = "v:lua.CountedFolding()"
vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
print(string.format("  foldexpr evaluations during one set_lines: %d (lines=%d)", eval_count, SIZE))
vim.cmd("qa!")
