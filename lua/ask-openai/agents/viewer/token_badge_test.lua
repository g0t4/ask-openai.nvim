require("ask-openai.helpers.test_setup").modify_package_path()
local assert = require "luassert"
local describe = require('devtools.tests.describe')

local TokenBadge = require("ask-openai.agents.viewer.token_badge")

--- Delete any buffers left over from prior tests/named-buffer reuse so each
--- test starts from a known state.
--- NOTE: scratch buffer names come back from nvim_buf_get_name as absolute
--- paths ("/cwd/AskAgentStatus"), so compare by path tail.
---@param bufnr integer
---@return boolean is_badge_buffer
local function is_badge_buffer(bufnr)
    local full_name = vim.api.nvim_buf_get_name(bufnr)
    local name_tail = vim.fn.fnamemodify(full_name, ":t")
    return name_tail == "AskAgentStatus"
end

local function wipe_badge_buffers()
    for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
        local is_badge_buffer = is_badge_buffer(bufnr)
        if is_badge_buffer and vim.api.nvim_buf_is_valid(bufnr) then
            pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
        end
    end
end

describe("TokenBadge", function()
    after_each(function()
        wipe_badge_buffers()
    end)

    it("names its buffer AskAgentStatus", function()
        local badge = TokenBadge:new(0)
        local full_name = vim.api.nvim_buf_get_name(badge.buf)
        local name_tail = vim.fn.fnamemodify(full_name, ":t")
        assert.are_equal(name_tail, "AskAgentStatus")
    end)

    it("reuses the existing named buffer instead of raising E95", function()
        -- regression: the badge buffer is unlisted (invisible to :buffers) and
        -- survives window close, so creating a second badge used to blow up with
        -- "E95: Buffer with this name already exists" from nvim_buf_set_name
        local first_badge = TokenBadge:new(0)
        local first_bufnr = first_badge.buf

        local second_badge = TokenBadge:new(0)
        assert.are_equal(second_badge.buf, first_bufnr)
    end)
end)
