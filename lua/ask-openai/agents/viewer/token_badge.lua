local FloatWindow = require("ask-openai.helpers.float_window")
local HLGroups = require("ask-openai.hlgroups")

--- The badge's buffer name. Unlisted buffers are invisible to `:buffers`, so a
--- surviving "AskAgentStatus" buffer is easy to miss while debugging E95s.
local BADGE_BUFFER_NAME = "AskAgentStatus"

--- Insert thousands separators into an integer for display (e.g. 12345 -> "12,345").
---@param n integer
---@return string
local function comma_separate(n)
    local s = tostring(n)
    local result = ""
    local count = 0
    for i = #s, 1, -1 do
        count = count + 1
        result = s:sub(i, i) .. result
        if count % 3 == 0 and i > 1 then
            result = "," .. result
        end
    end
    return result
end

--- A tiny borderless float that overlays the top-right corner of a parent window
--- and stays pinned there regardless of scrolling (unlike an extmark, which is
--- always anchored to a buffer line). Used to show a live token count.
---@class TokenBadge
---@field anchor_win_id integer
---@field win_id? integer
---@field buf integer
local TokenBadge = {}
TokenBadge.__index = TokenBadge

-- TODO can't this inherit from FloatWindow too so it is controllable?
--   if so then remove the hide() below and lets pull up hide into FloatWindow or even WindowController0Indexed

---@param anchor_win_id integer -- the window the badge is pinned to (top-right)
---@return TokenBadge
function TokenBadge:new(anchor_win_id)
    local self = setmetatable({}, { __index = TokenBadge })
    self.anchor_win_id = anchor_win_id
    self.win_id = nil
    -- * reuse the existing named buffer when one exists (same policy as
    --   FloatWindow:new): the badge buffer is unlisted, so after a window close
    --   it stays alive invisibly, and blindly set_name'ing a fresh buffer with
    --   the same name raises E95 "Buffer with this name already exists"
    local existing_bufnr = FloatWindow.find_buffer_by_name(BADGE_BUFFER_NAME)
    local badge_buffer_is_reusable = existing_bufnr ~= nil and vim.api.nvim_buf_is_valid(existing_bufnr)
    if badge_buffer_is_reusable then
        self.buf = existing_bufnr
    else
        -- * LISTED (not hidden): if this buffer ever outlives the badge window
        --   it must be visible in :buffers -- an invisible named buffer caused
        --   confusing "where is this coming from" E95 debugging
        local IS_LISTED_BUFFER = true
        local IS_SCRATCH_BUFFER = true
        self.buf = vim.api.nvim_create_buf(IS_LISTED_BUFFER, IS_SCRATCH_BUFFER)
        vim.api.nvim_buf_set_name(self.buf, BADGE_BUFFER_NAME)
    end
    return self
end

--- Show (or reposition) the badge with the given text.
---@param text string
function TokenBadge:show(text)
    if not self.anchor_win_id or not vim.api.nvim_win_is_valid(self.anchor_win_id) then
        return
    end

    local text_width = vim.str_utfindex(text)
    local anchor_width = vim.api.nvim_win_get_width(self.anchor_win_id)
    local col = math.max(0, anchor_width - text_width - 1)

    vim.bo[self.buf].modifiable = true
    vim.api.nvim_buf_set_lines(self.buf, 0, -1, false, { text })
    vim.bo[self.buf].modifiable = false

    local config = {
        relative = "win",
        win = self.anchor_win_id,
        row = 0,
        col = col,
        width = text_width,
        height = 1,
        style = "minimal",
        focusable = false,
        zindex = 100,
        noautocmd = true,
    }

    if self.win_id and vim.api.nvim_win_is_valid(self.win_id) then
        vim.api.nvim_win_set_config(self.win_id, config)
    else
        self.win_id = vim.api.nvim_open_win(self.buf, false, config)
    end

    vim.api.nvim_set_option_value("winhighlight", "NormalFloat:" .. HLGroups.TOKEN_BADGE, { win = self.win_id })
end

--- Show the live status in the top-right corner: model name and backend (no
--- labels, they're obvious) followed by the token count.
---@param total_tokens integer
---@param model_name? string
---@param backend? string
---@param suffix? string -- optional extra appended after the status (e.g. an animated pulse frame)
function TokenBadge:show_token_count(total_tokens, model_name, backend, suffix)
    local parts = {}
    if model_name and model_name ~= "" then
        parts[#parts + 1] = model_name
    end
    if backend and backend ~= "" then
        parts[#parts + 1] = backend
    end
    parts[#parts + 1] = "tokens: " .. comma_separate(total_tokens)
    if suffix and suffix ~= "" then
        parts[#parts + 1] = suffix
    end
    self:show(table.concat(parts, " · "))
end

--- Close the badge window (if open).
function TokenBadge:hide()
    if self.win_id and vim.api.nvim_win_is_valid(self.win_id) then
        pcall(vim.api.nvim_win_close, self.win_id, false)
    end
    self.win_id = nil
end

return TokenBadge
