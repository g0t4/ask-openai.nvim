local log = require("devtools.logs.logger").universal()
local diff_lines = require("ask-openai.frontends.diff_lines")
local ExtmarksSet = require("ask-openai.rewrites.ExtmarksSet")
local WindowController = require("ask-openai.rewrites.WindowController")
local HLGroups = require("ask-openai.hlgroups")

---@class Displayer
local Displayer = {}
Displayer.__index = Displayer

local placeholder_ns = vim.api.nvim_create_namespace("AskRewritePlaceholder")
local select_excerpt_mark_id = 11
local explain_error_mark_id = 31

function Displayer:new(_current_accept, _current_cancel)
    self = setmetatable({}, Displayer)
    self._current_cancel = _current_cancel
    self._current_accept = _current_accept
    self.window = WindowController.standalone_controller_for_current_window()
    self.marks = ExtmarksSet:new(self.window:buffer().buffer_number, "AskRewriteExtmarks")
    self.error_marks = ExtmarksSet:new(self.window:buffer().buffer_number, "AskRewriteErrorExtmarks")
    self.initial_tick = vim.api.nvim_buf_get_changedtick(self.marks.buffer_number)
    self.removed_original_lines = false
    return self
end

function Displayer:clear_extmarks()
    if not vim.api.nvim_buf_is_valid(self.marks.buffer_number) then return end
    self.marks:clear_all()
    self.error_marks:clear_all()
end

---@param selection Selection
---@param lines string[]
---@diagnostic disable-next-line: unused-function
function Displayer:show_green_preview_text(selection, lines)
    if #lines == 0 then
        self:clear_extmarks()
        return
    end

    local first_line = { { table.remove(lines, 1), HLGroups.ASK_REWRITE } }

    -- Format remaining lines for virt_lines
    local virt_lines = {}
    for _, line in ipairs(lines) do
        table.insert(virt_lines, { { line, HLGroups.ASK_REWRITE } })
    end

    self.marks:set(select_excerpt_mark_id, {

        -- Set extmark at the beginning of the selection
        start_line = selection:start_line_0indexed(),
        start_col = selection:start_col_0indexed(),

        virt_text = first_line,
        virt_lines = virt_lines,
        virt_text_pos = "overlay",
        hl_mode = "combine"
    })
end

---@param selection Selection
---@param new_text string
function Displayer:explain_error(selection, new_text)
    -- FYI quick hack for showing multiple errors
    --   test by using tools w/o --jinja flag server side => both STDOUT and STDERR have useful error messages
    --   => tools = tool_router.openai_tools()
    self._hack_previous_error_text = self._hack_previous_error_text or ""
    self._hack_previous_error_text = self._hack_previous_error_text .. '\n' .. new_text
    -- FYI I can polish this later, if it matters!
    -- by the way I love how these errors show!

    -- ?? any utility in leaving other extmarks too? i.e. failure mid generation? (probably not but just a thought)
    -- self:clear_extmarks()
    local lines = vim.split(self._hack_previous_error_text, '\n')
    local first_line = { { table.remove(lines, 1), HLGroups.EXPLAIN_ERROR } }
    local virt_lines = {}
    for _, line in ipairs(lines) do
        table.insert(virt_lines, { { line, HLGroups.EXPLAIN_ERROR } })
    end

    self.error_marks:set(explain_error_mark_id, {
        start_line = selection:start_line_0indexed(),
        start_col = selection:start_col_0indexed(),

        virt_text = first_line,
        virt_lines = virt_lines,
        virt_text_pos = "overlay",
        hl_mode = "combine"
    })
end

---@param selection Selection
---@param line_diff? boolean
function Displayer:on_response(selection, lines, line_diff)
    local buf = self.marks.buffer_number
    if not vim.api.nvim_buf_is_loaded(buf) or vim.api.nvim_buf_get_changedtick(buf) ~= (self.preview_tick or self.initial_tick) then return end
    local extmark_lines = diff_lines(vim.split(selection.original_text, "\n"), lines, line_diff)
    if #extmark_lines < 1 then
        log:info('no lines')
        return
    end

    local start_line_0i = selection:start_line_0indexed()
    local end_line_0i = selection:end_line_0indexed()

    -- delete original lines (that way only diff shows in extmarks)
    if not self.removed_original_lines then
        self.original_lines = vim.api.nvim_buf_get_lines(buf, start_line_0i, end_line_0i + 1, true)
        vim.api.nvim_buf_set_lines(buf, start_line_0i, end_line_0i + 1, true, { "" })
        self.placeholder = vim.api.nvim_buf_set_extmark(buf, placeholder_ns, start_line_0i, 0, {})
        self.preview_tick = vim.api.nvim_buf_get_changedtick(buf)
        self.removed_original_lines = true
    end

    local first_extmark_line = table.remove(extmark_lines, 1)

    self.marks:set(select_excerpt_mark_id, {
        start_line = start_line_0i,
        start_col = 0,
        virt_text = first_extmark_line,
        virt_lines = extmark_lines,
        virt_text_pos = 'overlay',
    })

end

--- Replace exactly one placeholder. Rejecting before a preview must never
--- undo an unrelated edit. Keep acceptance and preview in one undo block.
function Displayer:replace_preview(lines)
    local buf = self.marks.buffer_number
    if not self.removed_original_lines or not vim.api.nvim_buf_is_valid(buf) then return end
    self.removed_original_lines = false
    local row = vim.api.nvim_buf_get_extmark_by_id(buf, placeholder_ns, self.placeholder, {})[1]
    vim.api.nvim_buf_del_extmark(buf, placeholder_ns, self.placeholder)
    if not row or vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] ~= "" then
        vim.notify("Rewrite placeholder was edited. Skipping replacement.", vim.log.levels.WARN)
        return
    end
    vim.api.nvim_buf_call(buf, function()
        if vim.api.nvim_buf_get_changedtick(buf) == self.preview_tick then vim.cmd("undojoin") end
        vim.api.nvim_buf_set_lines(buf, row, row + 1, true, lines)
    end)
end

function Displayer:accept()
    vim.schedule(function()
        log:info('Accepting')
        self:remove_keymaps()
        self:clear_extmarks()
        self._current_accept()
    end)
end

function Displayer:reject()
    vim.schedule(function()
        -- log:info('Rejecting')
        self:remove_keymaps()
        self:clear_extmarks()

        -- * reverse the removed lines
        self:replace_preview(self.original_lines)

        self._current_cancel()
    end)
end

function Displayer:set_keymaps()
    vim.keymap.set({ 'i', 'n' }, '<Tab>', function() self:accept() end, { expr = true, buffer = true })
    vim.keymap.set({ 'i', 'n' }, '<Esc>', function() self:reject() end, { expr = true, buffer = true })
end

function Displayer:remove_keymaps()
    vim.cmd([[
      silent! iunmap <buffer> <Tab>
      silent! iunmap <buffer> <Esc>

      silent! nunmap <buffer> <Tab>
      silent! nunmap <buffer> <Esc>
    ]])
end

return Displayer
