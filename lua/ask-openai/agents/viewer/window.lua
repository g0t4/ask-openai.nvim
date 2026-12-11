local LinesBuilder = require("ask-openai.agents.viewer.lines_builder")
local HLGroups = require("ask-openai.hlgroups")
local FloatWindow = require("ask-openai.helpers.float_window")
local TokenBadge = require("ask-openai.agents.viewer.token_badge")
local PulseDots = require("ask-openai.agents.viewer.pulse_dots")
local layout = require("ask-openai.agents.viewer.layout")
local log = require("devtools.logs.logger"):universal()

---@class AgentWindow : FloatWindow
---@field window_id number
---@field _agent_is_running boolean
---@field _token_badge? TokenBadge
---@field _last_token_count? integer
---@field _last_model_name? string
---@field _last_backend? string
---@field _pulse? PulseDots -- bouncing dots shown while the agent is running
---@field _pulse_char_total? integer -- cumulative streamed chars this turn (for delta tracking)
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
    -- content height. The invisible border still reserves the top/bottom rows so no
    -- box is drawn, but we extend one row taller than the old shared-border math so
    -- the chat's last content line lands on the input box's (invisible) top border
    -- row - closing the one-line gap that appeared once both borders became
    -- invisible. The two windows sit flush and are told apart purely by background
    -- color (chat blends into the editor bg).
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

--- Get the token badge, creating it (or re-anchoring it) as needed.
---@return TokenBadge? -- nil when the window is gone
function AgentWindow:_ensure_token_badge()
    if not self:_is_window_open() then
        return nil
    end
    if not self._token_badge or self._token_badge.anchor_win_id ~= self.window_id then
        if self._token_badge then
            self._token_badge:hide()
        end
        self._token_badge = TokenBadge:new(self.window_id)
    end
    return self._token_badge
end

--- Display the live status (model, backend, token count) as a badge pinned to
--- the top-right corner of the chat window. The badge follows the viewport (not
--- a buffer line), so it stays visible regardless of scrolling.
---@param total_tokens integer
---@param model_name? string
---@param backend? string
function AgentWindow:set_token_count(total_tokens, model_name, backend)
    self._last_token_count = total_tokens
    if model_name then self._last_model_name = model_name end
    if backend then self._last_backend = backend end
    local badge = self:_ensure_token_badge()
    if badge then
        badge:show_token_count(total_tokens, self._last_model_name, self._last_backend)
    end
end

--- Re-render the badge with the last known status (model/backend/token count).
--- Used when a pulse ends and the status should come back.
function AgentWindow:_restore_status_badge()
    if self._last_token_count then
        self:set_token_count(self._last_token_count)
    else
        self:_hide_token_badge()
    end
end

--- Show the current pulse frame in the badge (creating the badge if needed).
--- When a prior-turn status exists, keep it visible alongside the dots: the
--- count can't be any fresher mid-turn (usage only arrives on the done chunk),
--- and it is the at-a-glance signal for context size. Dots alone on first turn.
function AgentWindow:_show_pulse_frame()
    local badge = self:_ensure_token_badge()
    if badge and self._pulse then
        if self._last_token_count then
            badge:show_token_count(self._last_token_count, self._last_model_name, self._last_backend, self._pulse:render())
        else
            badge:show(self._pulse:render())
        end
    end
end

--- Feed the pulse the cumulative streamed-char total for this turn. The window
--- diffs against what it has already seen, so callers can pass the running
--- total (e.g. content + reasoning length of the accumulated message). Chars
--- are a model-independent rate signal, unlike tokens.
---@param streamed_char_total integer
function AgentWindow:pulse_chars(streamed_char_total)
    if not self._pulse then
        return
    end
    local new_chars = streamed_char_total - (self._pulse_char_total or 0)
    self._pulse_char_total = streamed_char_total
    if new_chars <= 0 then
        return
    end
    if self._pulse:note_units(new_chars) then
        self:_show_pulse_frame()
    end
end

--- Hide the token badge (e.g. on window close).
function AgentWindow:_hide_token_badge()
    if self._token_badge then
        self._token_badge:hide()
    end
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
    self:_hide_token_badge()
    -- close OUR window specifically (not `0`, which is whatever has focus, e.g. the input box);
    -- _is_window_open guards against a recycled id closing some unrelated window
    if self:_is_window_open() then
        pcall(vim.api.nvim_win_close, self.window_id, true)
    end
    self.window_id = nil
end

function AgentWindow:open()
    FloatWindow.open(self)
    -- TODO any issues with buffer()?
    -- * resume the turn indicators: if the agent is still running (window was
    --   closed/reopened mid-turn) re-anchor the badge to the new window and
    --   resume the pulse -- _pulse/_pulse_char_total survive close() so the
    --   dots pick up mid-animation instead of restarting. Otherwise restore
    --   the last status (token count) if we have one.
    if self._agent_is_running and self._pulse then
        self:_show_pulse_frame()
    elseif self._last_token_count then
        self:set_token_count(self._last_token_count)
    end
    return self
end

--- Track whether the agent is running. While running, the badge shows the
--- bouncing-dots pulse (driven by arriving chars); when it stops, the badge
--- reverts to the last status (or hides if there was never one).
---@param value boolean
function AgentWindow:mark_agent_running(value)
    self._agent_is_running = value
    if value then
        -- * start a new pulse: show the first frame immediately so "running"
        --   is visible even before the first char arrives
        self._pulse = PulseDots:new()
        self._pulse_char_total = 0
        self:_show_pulse_frame()
    else
        self._pulse = nil
        self._pulse_char_total = nil
        self:_restore_status_badge()
    end
end

return AgentWindow
