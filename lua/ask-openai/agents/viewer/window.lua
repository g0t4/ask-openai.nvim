local LinesBuilder = require("ask-openai.agents.viewer.lines_builder")
local HLGroups = require("ask-openai.hlgroups")
local FloatWindow = require("ask-openai.helpers.float_window")
local TokenBadge = require("ask-openai.agents.viewer.token_badge")
local layout = require("ask-openai.agents.viewer.layout")
local log = require("devtools.logs.logger"):universal()

--- Unicode spinner frames for smooth animation.
local SPINNER_FRAMES = { '⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏' }

---@class AgentWindow : FloatWindow
---@field window_id number
---@field _model_name string
---@field _spinner_handle? table -- vim.loop.timer_t handle
---@field _spinner_idx number
---@field _base_title string
---@field _agent_is_running boolean
---@field _token_badge? TokenBadge
---@field _last_token_count? integer
local AgentWindow = {}
setmetatable(AgentWindow, { __index = FloatWindow })
AgentWindow.__index = AgentWindow -- technically not needed for singleton but doesn't hurt

--- Fill the usable screen above the user input box (full width, no centering).
--- The input box reserves `layout.INPUT_HEIGHT` content rows at the bottom of the
--- usable float area (`layout.editor_height()`, which excludes the command line).
--- Because float borders are drawn OUTSIDE the config area, we subtract an extra
--- row so this window's bottom border lands on the same row as the input box's
--- top border (a single shared border row, no content overlap).
--- NOTE: defined with DOT (not colon) to match FloatWindow.window_config's signature.
---@param opts FloatWindowOptions
---@return vim.api.keyset.win_config
function AgentWindow.window_config(opts)
    -- content height. The invisible border still reserves the top/bottom rows so the
    -- spinner title + footer keep rendering, but no box is drawn. We extend one row
    -- taller than the old shared-border math so the chat's last content line lands on
    -- the input box's (invisible) top border row - closing the one-line gap that
    -- appeared once both borders became invisible. The two windows sit flush and are
    -- told apart purely by background color (chat blends into the editor bg).
    local win_height = math.max(1, layout.editor_height() - layout.input_height())
    local win_width = vim.o.columns
    return {
        row = 0,
        col = 0,
        width = win_width,
        height = win_height,
        relative = "editor",
        style = "minimal",
        -- empty border cells => no visible box, but the title/footer rows remain
        border = { "", "", "", "", "", "", "", "" },
        -- blend the chat viewer into the editor background (no tinted pane)
        winhighlight = "NormalFloat:Normal",
    }
end

function AgentWindow.new()
    -- FYI this is not really "new" per se... b/c AgentWindow is a single instance but that is in how the consumers use this, we could easily make this multi instance (i.e. multiple agents)

    ---@type FloatWindowOptions
    local opts = {
        -- TODO!!! test nvim performance in terms of lag with extmarks with and without markdown filetype, use and old trace to quantify... agent should do this
        -- filetype = "markdown",
        buffer_name = 'AskAgentMessages',
    }

    -- NOTE: pass `AgentWindow` as the receiver so the instance inherits from this class
    -- from the start (giving us our top-filling window_config) on the initial open,
    -- rather than opening centered via FloatWindow and re-parenting after.
    -- FYI only ever one AgentWindow, hence using it as a singleton here when subclassing it from FloatWindow
    local instance = FloatWindow.new(AgentWindow, opts)
    instance._model_name = nil

    -- * buffer local keymaps
    vim.keymap.set('n', '<leader>c', function() instance:clear() end,
        { buffer = instance:buffer().buffer_number, desc = "clear the chat window, and eventually the message history" })

    -- manually trigger LSP attach, b/c scratch buffers are normally not auto attached
    local client = vim.lsp.get_clients({ name = "ask_ls" })[1]
    if client then vim.lsp.buf_attach_client(instance.buffer_number, client.id) end

    -- * folding options
    -- FYI manual (NOT expr): foldmethod=expr re-evaluates foldexpr for EVERY
    -- buffer line on EVERY nvim_buf_set_lines (measured in wip/perf/). And due
    -- to the buffer()-per-call bug (see WindowController), the expr fn read an
    -- EMPTY folds list every time => folds never rendered while still paying
    -- the per-write eval cost. We already compute the exact fold ranges
    -- ourselves (LinesBuilder fold marks -> BufferController.folds), so manual
    -- + reapply-from-that-list-after-each-replace is equivalent and cheaper.
    -- See .agents/todos/investigate-nvim-harness-streaming-text-sluggish.md
    vim.opt_local.foldmethod = "manual"
    vim.opt_local.foldenable = true
    vim.opt_local.foldlevel = 0 -- CLOSE all folds with higher number, thus 0 == ALL (equiv to zM => foldenable + foldlevel=0)

    -- assistants tend to write long paragraphs w/o \n line breaks, definitely need to wrap!
    vim.opt_local.wrap = true

    return instance
end

function AgentWindow:update_model_name(model_name)
    self._model_name = model_name
    self:rebuild_title()
end

--- Display the live token count as a badge pinned to the top-right corner of the
--- chat window. The badge follows the viewport (not a buffer line), so it stays
--- visible regardless of scrolling.
---@param total_tokens integer
function AgentWindow:set_token_count(total_tokens)
    if not self.window_id or not vim.api.nvim_win_is_valid(self.window_id) then
        return
    end
    self._last_token_count = total_tokens
    if not self._token_badge or self._token_badge.anchor_win_id ~= self.window_id then
        if self._token_badge then
            self._token_badge:hide()
        end
        self._token_badge = TokenBadge:new(self.window_id)
    end
    self._token_badge:show_token_count(total_tokens)
end

--- Hide the token badge (e.g. on window close).
function AgentWindow:_hide_token_badge()
    if self._token_badge then
        self._token_badge:hide()
    end
end

function AgentWindow:rebuild_title()
    -- * rebuild title
    local parts = {}
    if self._spinner_frame then
        table.insert(parts, self._spinner_frame)
    end
    if self._model_name then
        table.insert(parts, self._model_name)
    end
    if self._base_title then
        table.insert(parts, self._base_title)
    end
    local title = table.concat(parts, " - ")
    self:set_title(title)

    -- * rebuild footer (currently one part only)
    local footer_parts = {}
    if self._spinner_frame then
        table.insert(footer_parts, self._spinner_frame)
    end
    if self._footer then
        table.insert(footer_parts, self._footer)
    end
    local footer = table.concat(footer_parts, " - ")
    self:set_footer(footer)
end

---@param base_title? string -- optional static text to display alongside the spinner
function AgentWindow:ensure_spinner_running(base_title)
    if not self.window_id or not vim.api.nvim_win_is_valid(self.window_id) then
        return
    end

    if base_title then
        self._base_title = base_title
    end

    if not self._spinner_handle then
        self._spinner_idx = 1

        -- * timer fires every 100ms for smooth animation
        local handle = vim.loop.new_timer()
        handle:start(0, 100, function()
            if not self._agent_is_running then
                -- stop when agent is done
                -- or never start if agent isn't running
                self:stop_spinner()
                return
            end

            -- Must schedule into normal event loop since nvim_win_is_valid can't be called in fast events
            vim.schedule(function()
                if not vim.api.nvim_win_is_valid(self.window_id) then
                    handle:stop()
                    return
                end

                self._spinner_idx = (self._spinner_idx % #SPINNER_FRAMES) + 1
                self._spinner_frame = SPINNER_FRAMES[self._spinner_idx]

                self:rebuild_title()
            end)
        end)

        self._spinner_handle = handle
    end
end

--- Stop the spinner animation and optionally set a final static title.
---@param final_title? string -- optional title to set after stopping the spinner
function AgentWindow:stop_spinner(final_title)
    if self._spinner_handle then
        self._spinner_handle:stop()
        self._spinner_handle:close()
        self._spinner_handle = nil
    end

    self._spinner_frame = nil
    self._base_title = final_title or self._base_title
    self:mark_agent_running(false) -- FYI consider cart/horse... mark agent running might be how I want to stop the spinner, instead of stop spinner => mark agent running (false)...
    self:rebuild_title()
end

---@type ExplainError
function AgentWindow:explain_error(text)
    local lines = LinesBuilder:new()
    lines:create_marks_namespace()
    lines:append_styled_text(text, HLGroups.EXPLAIN_ERROR)
    lines:append_blank_line()
    self:append_styled_lines(lines)
end

---@param lines LinesBuilder
function AgentWindow:append_styled_lines(lines)
    local buffer = self:buffer()
    buffer:append_styled_lines(lines)
end

--- clear the window contents only (not message history)
function AgentWindow:clear()
    self:buffer():clear()
end

function AgentWindow:close()
    -- stop the spinner animation before closing
    self:stop_spinner()
    self:_hide_token_badge()
    -- close OUR window specifically (not `0`, which is whatever has focus, e.g. the input box)
    if self.window_id and vim.api.nvim_win_is_valid(self.window_id) then
        pcall(vim.api.nvim_win_close, self.window_id, true)
    end
    self.window_id = nil
end

function AgentWindow:open()
    FloatWindow.open(self)
    -- TODO any issues with buffer()?
    self:ensure_spinner_running() -- it will stop itself
    -- * restore the token badge if we have a count from a prior session
    if self._last_token_count then
        self:set_token_count(self._last_token_count)
    end
    return self
end

function AgentWindow:mark_agent_running(value)
    self._agent_is_running = value
end

return AgentWindow
