local FloatWindow = require("ask-openai.helpers.float_window")

--- A VirtualWindow owns the TWO lifetimes that older window types conflated:
---
---   * a BUFFER that lives for the whole nvim session (named, listed, scratch)
---     and survives every window close -- only :destroy() wipes it
---   * WINDOWS that come and go as needed to show/hide that buffer
---
--- Consumers only ever handle ONE object with :show()/:hide()/:destroy();
--- buffer and window ids are internal details (escape-hatch accessors exist
--- for migration -- e.g. buffer-local keymaps -- but no lifecycle path
--- depends on callers tracking ids).
---
--- Robustness guarantees (each is tested in virtual_window_test.lua):
---   * content is snapshotted to memory on :hide(), :snapshot(), and on
---     external window close (WinClosed). If the buffer is later wiped by
---     anything, the next :show()/buffer access recreates it and restores the
---     snapshot -- old content comes back in a NEW buffer.
---   * nvim RECYCLES window ids, so :is_shown() verifies the id still
---     displays OUR buffer before trusting it.
---   * a buffer name owned by a live instance cannot be double-claimed
---     (:new errors); an orphan buffer with our name is ADOPTED (never E95).
---   * VimResized re-applies window_config while shown.
---
--- Content loss is only possible on the two UNINTENDED paths: buffer wiped
--- externally with no prior snapshot, or :destroy().

---@class VirtualWindowOptions
---@field name string @ buffer name (required; unique across live instances)
---@field window_config fun(self: VirtualWindow): vim.api.keyset.win_config @ required; float geometry/style
---@field filetype? string @ applied to the buffer on (re)creation
---@field listed? boolean @ buffer listed in :buffers (default true -- invisible buffers caused E95 mystery debugging)
---@field enter? boolean @ enter the window on :show() (default true)
---@field winhighlight? string @ window option applied after open (not an nvim_open_win config key)
---@field on_show? fun(self: VirtualWindow)
---@field on_hide? fun(self: VirtualWindow) @ also fired when the window closes by other means (e.g. :q)

---@class VirtualWindow
local VirtualWindow = {}
VirtualWindow.__index = VirtualWindow

--- Live instances by buffer name: conflict detection for :new().
---@type table<string, VirtualWindow>
local live_instances = {}

---@param opts VirtualWindowOptions
---@return VirtualWindow
function VirtualWindow:new(opts)
    local has_valid_name = type(opts and opts.name) == "string" and opts.name ~= ""
    if not has_valid_name then
        error("VirtualWindow:new requires a non-empty opts.name")
    end
    local has_window_config = type(opts.window_config) == "function"
    if not has_window_config then
        error("VirtualWindow:new requires opts.window_config (fun(self): vim.api.keyset.win_config)")
    end
    local name_is_taken = live_instances[opts.name] ~= nil
    if name_is_taken then
        error("VirtualWindow: an instance already owns buffer name '" .. opts.name .. "'; destroy it before creating another")
    end

    local self = setmetatable({}, VirtualWindow)
    self.opts = opts
    self._bufnr = nil
    self._winid = nil
    ---@type string[]|nil -- content saved at last hide()/snapshot()/external close
    self._content_snapshot = nil
    self._augroup_id = nil

    live_instances[opts.name] = self
    self:_ensure_buffer()
    return self
end

--- Return a valid buffer, (re)creating it -- and restoring the last snapshot
--- into it -- if it was wiped by anything external. Every buffer-touching
--- method goes through here; that is the whole "robust to buffer deletion"
--- guarantee in one place.
---@return integer bufnr
function VirtualWindow:_ensure_buffer()
    local buffer_is_valid = self._bufnr ~= nil and vim.api.nvim_buf_is_valid(self._bufnr)
    if buffer_is_valid then
        return self._bufnr
    end

    -- * (re)create: adopt an orphan buffer with our name if one exists
    --   (prevents E95 and keeps whatever content it has); else create fresh.
    --   Never adopt a buffer whose name belongs to ANOTHER live instance.
    local orphan_bufnr = FloatWindow.find_buffer_by_name(self.opts.name)
    local name_owner = live_instances[self.opts.name]
    local may_adopt_orphan = orphan_bufnr ~= nil and (name_owner == nil or name_owner == self)
    if may_adopt_orphan then
        self._bufnr = orphan_bufnr
    else
        local is_listed = self.opts.listed ~= false
        local is_scratch = true
        self._bufnr = vim.api.nvim_create_buf(is_listed, is_scratch)
        if self.opts.filetype then
            vim.api.nvim_set_option_value("filetype", self.opts.filetype, { buf = self._bufnr })
        end
        vim.api.nvim_buf_set_name(self._bufnr, self.opts.name)
    end

    -- * restore content saved at last hide(): buffer deleted externally =>
    --   old content comes back in the new buffer
    local has_snapshot = self._content_snapshot ~= nil
    if has_snapshot then
        vim.bo[self._bufnr].modifiable = true
        vim.api.nvim_buf_set_lines(self._bufnr, 0, -1, false, self._content_snapshot)
        vim.bo[self._bufnr].modifiable = false
    end

    return self._bufnr
end

--- Is our window currently open AND displaying our buffer?
--- (nvim recycles window ids, so validity alone is not enough.)
---@return boolean
function VirtualWindow:is_shown()
    return self._winid ~= nil
        and vim.api.nvim_win_is_valid(self._winid)
        and vim.api.nvim_win_get_buf(self._winid) == self._bufnr
end

--- Show the buffer in a float window. Idempotent: showing an already-shown
--- window is a no-op.
---@return VirtualWindow self
function VirtualWindow:show()
    if self:is_shown() then
        return self
    end
    local bufnr = self:_ensure_buffer()

    local config = self.opts.window_config(self)
    -- `winhighlight` is a window option and `enter` is a positional arg, NOT
    -- nvim_open_win config keys: pull both out before opening.
    local winhighlight = config.winhighlight or self.opts.winhighlight
    config.winhighlight = nil
    local should_enter = config.enter
    config.enter = nil
    if should_enter == nil then
        should_enter = self.opts.enter ~= false
    end

    self._winid = vim.api.nvim_open_win(bufnr, should_enter, config)
    if winhighlight then
        vim.api.nvim_set_option_value("winhighlight", winhighlight, { win = self._winid })
    end

    self:_watch_window()
    if self.opts.on_show then
        self.opts.on_show(self)
    end
    return self
end

--- Hide: close the window (if any), KEEP the buffer, and snapshot its content
--- to memory so a later buffer loss can be recovered on show().
---@return VirtualWindow self
function VirtualWindow:hide()
    local window_was_shown = self:is_shown()
    if window_was_shown then
        -- nil the id BEFORE closing: WinClosed fires (synchronously or async)
        -- and its ownership check (`closed == self._winid`) must FAIL, else
        -- _on_window_gone would double-fire on_hide
        local winid_to_close = self._winid
        self._winid = nil
        pcall(vim.api.nvim_win_close, winid_to_close, true)
    end
    self:snapshot()
    if window_was_shown and self.opts.on_hide then
        self.opts.on_hide(self)
    end
    return self
end

--- Save the current buffer content to memory (restore source after buffer loss).
--- :hide() and external window close do this automatically.
---@return VirtualWindow self
function VirtualWindow:snapshot()
    local buffer_is_valid = self._bufnr ~= nil and vim.api.nvim_buf_is_valid(self._bufnr)
    if not buffer_is_valid then
        -- nothing to save; keep any previous snapshot rather than clobber it
        return self
    end
    self._content_snapshot = vim.api.nvim_buf_get_lines(self._bufnr, 0, -1, false)
    return self
end

--- Track this instance's window lifecycle:
---   * WinClosed drops the window id (and snapshots content) when the window
---     closes by ANY means (:q, :bd, external automation, ...)
---   * VimResized re-applies window_config while shown
--- One augroup per instance, removed on :destroy().
function VirtualWindow:_watch_window()
    if self._augroup_id then
        return
    end
    self._augroup_id = vim.api.nvim_create_augroup("virtual_window_" .. self.opts.name, { clear = true })

    vim.api.nvim_create_autocmd("WinClosed", {
        group = self._augroup_id,
        callback = function(args)
            local closed_win_id = tonumber(args.match)
            local is_our_window = closed_win_id ~= nil and closed_win_id == self._winid
            if is_our_window then
                self:_on_window_gone()
            end
        end,
    })

    vim.api.nvim_create_autocmd("VimResized", {
        group = self._augroup_id,
        callback = function()
            if not self:is_shown() then
                return
            end
            local config = self.opts.window_config(self)
            -- `winhighlight` (win option) and `enter` (open_win positional arg)
            -- are not valid nvim_win_set_config keys:
            local winhighlight = config.winhighlight
            config.winhighlight = nil
            config.enter = nil
            local config_was_applied = pcall(vim.api.nvim_win_set_config, self._winid, config)
            if winhighlight and config_was_applied then
                vim.api.nvim_set_option_value("winhighlight", winhighlight, { win = self._winid })
            end
        end,
    })
end

--- The window closed by other means: drop the id, save content, fire on_hide.
--- (Programmatic :hide() nils _winid BEFORE this event arrives, so on_hide
--- never double-fires.)
function VirtualWindow:_on_window_gone()
    if self._winid == nil then
        return
    end
    self._winid = nil
    self:snapshot()
    if self.opts.on_hide then
        self.opts.on_hide(self)
    end
end

--- Destroy: close the window, WIPE the buffer, drop the snapshot and free the
--- name for a future instance. The only intended path that loses content.
---@return VirtualWindow self
function VirtualWindow:destroy()
    if self:is_shown() then
        pcall(vim.api.nvim_win_close, self._winid, true)
    end
    self._winid = nil
    local buffer_is_valid = self._bufnr ~= nil and vim.api.nvim_buf_is_valid(self._bufnr)
    if buffer_is_valid then
        pcall(vim.api.nvim_buf_delete, self._bufnr, { force = true })
    end
    self._bufnr = nil
    self._content_snapshot = nil
    if self._augroup_id then
        pcall(vim.api.nvim_del_augroup_by_id, self._augroup_id)
        self._augroup_id = nil
    end
    if live_instances[self.opts.name] == self then
        live_instances[self.opts.name] = nil
    end
    return self
end

-- * content access (all recreate the buffer if it was wiped, restoring snapshot)

---@return string[]
function VirtualWindow:get_lines()
    local bufnr = self:_ensure_buffer()
    return vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
end

---@param lines string[]
---@return VirtualWindow self
function VirtualWindow:set_lines(lines)
    local bufnr = self:_ensure_buffer()
    local lines_to_set = (#lines > 0) and lines or { "" }
    vim.bo[bufnr].modifiable = true
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines_to_set)
    vim.bo[bufnr].modifiable = false
    return self
end

---@param lines string[]
---@return VirtualWindow self
function VirtualWindow:append_lines(lines)
    if #lines == 0 then
        return self
    end
    local bufnr = self:_ensure_buffer()
    vim.bo[bufnr].modifiable = true
    vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, lines)
    vim.bo[bufnr].modifiable = false
    return self
end

---@return integer
function VirtualWindow:line_count()
    local bufnr = self:_ensure_buffer()
    return vim.api.nvim_buf_line_count(bufnr)
end

--- Escape hatch for buffer-level setup (keymaps, autocmds, LSP attach) without
--- callers holding the id: fn receives the (guaranteed-alive) buffer number.
---@param fn fun(bufnr: integer)
---@return VirtualWindow self
function VirtualWindow:with_buffer(fn)
    fn(self:_ensure_buffer())
    return self
end

--- Make our window the current window (no-op when not shown).
---@return VirtualWindow self
function VirtualWindow:focus()
    if self:is_shown() then
        vim.api.nvim_set_current_win(self._winid)
    end
    return self
end

---@return string
function VirtualWindow:name()
    return self.opts.name
end

---@return boolean
function VirtualWindow:is_buffer_alive()
    return self._bufnr ~= nil and vim.api.nvim_buf_is_valid(self._bufnr)
end

--- Escape hatch: the buffer number (for buffer-local keymaps etc.).
--- Lifecycle never depends on callers tracking this.
---@return integer|nil bufnr
function VirtualWindow:buffer_number()
    return self._bufnr
end

--- Escape hatch: the current window id (nil when hidden).
---@return integer|nil winid
function VirtualWindow:window_id()
    return self._winid
end

return VirtualWindow
