local dots = require("ask-openai.frontends.thinking.dots")
local HLGroups = require("ask-openai.hlgroups")
local log = require("devtools.logs.logger").universal()
local CursorController = require "ask-openai.predictions.cursor_controller"
local FIMPerformance = require("ask-openai.predictions.fim_performance")
local markdown_strip = require("ask-openai.predictions.markdown_strip")
local edit_alignment = require("ask-openai.predictions.edit_alignment")
local trace_patch = require("ask-openai.predictions.trace_patch")
local diff_lines = require("ask-openai.frontends.diff_lines")

---@class Prediction
---@field id integer
---@field bufnr integer
---@field completion? AccumulatedCompletion
---@field partial? {buffer: string[], cursor: integer, start: integer, rows: integer, replaced: integer, prefix: string}
---@field accepted_all? boolean
---@field rendered_tick? integer
---@field conceal_window? integer
---@field rendered_bytes integer
---@field accepted_at_bytes? integer
---@field remaining? string -- unaccepted part of the aligned edit at the last accept
---@field first_line: string
---@field rest_of_lines: string[]
---@field insertion_line_base0: integer? -- where the delta inserts (buffer line, 0-indexed)
---@field insertion_col_base0: integer?  -- where the delta inserts (buffer col, 0-indexed)
---@field replace_start_line_base0: integer? -- buffer line to replace from (nil = pure insert)
---@field replace_start_col_base0: integer?  -- buffer col to replace from
---@field replace_end_line_base0: integer?   -- buffer line to replace to (exclusive)
---@field replace_end_col_base0: integer?    -- buffer col to replace to (exclusive)
---@field _original_conceallevel: integer?   -- saved conceallevel for diff display
---@field _original_concealcursor: string?   -- saved concealcursor for diff display
---@field trace_filename string
---@field trace_snapshot? table
---@field line_edit? EditAligned
---@field has_prediction boolean
---@field abandoned boolean         # user aborted prediction
---@field skip_text_changed_from_accept_suggestion boolean
---@field failures string[]
---@field done boolean
---
---@field private started_content boolean # once content is shown, don't regress back to reasoning
---
---@field start_time number
---@field performance FIMPerformance   # timing/lifecycle state for this prediction
---@field fim_request? CurlRequest
---
---@field rag_cancel? fun()          # cancels the in-flight RAG query
---
---@field apply_template_only boolean -- true means send FIM to /apply-template endpoint (not real FIM) and just log the prompt (saves me from running --verbose-prompt with llama-server which is heavy for all requests and not easily toggled)
---
local Prediction = {}
local instance_metatable = { __index = Prediction }
local extmarks_ns_id = vim.api.nvim_create_namespace("ask-universal")

---@alias PredictionParameters { bufnr: integer, apply_template_only: boolean, }

---@param params? PredictionParameters
---@return Prediction
function Prediction.new(params)
    local self = {} -- FYI after changing to self being a new instance per prediction... instead of all using Prediction singleton... I might have issues w/ cancel/abort/back2back predictions as I type... just keep that in mind

    -- id was originaly intended to track current prediction and not let past predictions write to extmarks (for example)
    self.id = vim.uv.hrtime() -- might not need id if I can use object reference instead, we will see (id is helpful if I need to roundtrip identity outside lua process)
    -- (nanosecond) time based s/b sufficient, esp b/c there should only ever be one prediction at a time.. even if multiple in short time (b/c of keystrokes, there is gonna be 1ms or so between them at most)
    log:info("new PREDICTION id=" .. self.id .. " bufnr=" .. params.bufnr)

    if params.bufnr == nil or params.bufnr == 0 then
        error("YOU MUST PASS BUFFER NUMBER (bufnr) when creating a prediction now")
    end
    self.bufnr = params.bufnr
    -- Logging can finish after the source buffer has been renamed or wiped.
    self.trace_filename = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(self.bufnr), ":t")
    self.abandoned = false
    self.skip_text_changed_from_accept_suggestion = false
    self.started_content = false
    self.start_time = os.time()
    self.performance = FIMPerformance:new()
    self.rendered_bytes = 0
    self.rag_cancel = nil
    self.failures = {}
    self.done = false

    params = params or {}
    self.apply_template_only = params.apply_template_only


    setmetatable(self, instance_metatable)
    return self
end

function Prediction:finalize_prediction()
    self.done = true
    -- Empty, unaligned and reasoning-only completions have no final edit.
    if not self.has_prediction and #self.failures == 0 then self:clear_extmarks() end
end

function Prediction:get_reasoning()
    return self.completion and self.completion.reasoning_content or ""
end

--- Keep the model output intact for logging. The displayed remainder may
--- exclude an anchor or echoed context, so it is not simply a raw offset.
function Prediction:prediction_text()
    local content = self.completion and self.completion.content or ""
    if self.partial or self.accepted_all then return self.remaining end
    if self.remaining == nil then return content end
    return self.remaining .. content:sub(self.accepted_at_bytes + 1)
end

function Prediction:any_chunks()
    return self:prediction_text() ~= ""
end

---@param text string
---@return string[] lines
local function split_lines(text)
    ---@type string[]
    local lines = {}
    for line in text:gmatch("[^\r\n]+") do
        table.insert(lines, line)
    end
    return lines
end

---@param bufnr integer
---@return boolean
function Prediction._is_markdown_buffer(bufnr)
    return vim.bo[bufnr].filetype == "markdown"
end

function Prediction:is_verbatim()
    return (self.completion and self.completion.completion_type == "raw")
        or Prediction._is_markdown_buffer(self.bufnr)
end

-- Re-align later chunks against the original context. Otherwise a trailing
-- anchor arriving after a partial accept becomes literal suggested text.
local function pending_edit(self, cursor)
    local progress = self.partial
    local buffer = progress and progress.buffer or vim.api.nvim_buf_get_lines(self.bufnr, 0, -1, false)
    local text = markdown_strip.strip_inline_backticks(self.completion and self.completion.content or "")
    local edit = edit_alignment.align(text, buffer, progress and progress.cursor or cursor.line_base0)
    self.trace_snapshot = trace_patch.aligned(buffer, edit)
    if not progress then return edit end
    self.remaining = ""
    if not edit or edit.insertion_line_base0 ~= progress.start then return nil end

    local lines = vim.list_slice(edit.insertion_lines, progress.rows + 1)
    if #lines == 0 or lines[1]:sub(1, #progress.prefix) ~= progress.prefix then return nil end
    self.remaining = table.concat(lines, "\n"):sub(#progress.prefix + 1)
    local row = progress.start + progress.rows
    local old_count = (edit.replace_end_line_base0 or progress.start) - progress.start
    local pending = math.max(0, old_count - progress.replaced)
    if progress.prefix ~= "" then pending = pending + 1 end
    edit.insertion_lines = lines
    edit.insertion_line_base0 = row
    edit.replace_start_line_base0 = pending > 0 and row or nil
    edit.replace_end_line_base0 = pending > 0 and row + pending or nil
    return edit
end

function Prediction:fim_fixes()
    local controller = CursorController:new()
    local cursor = controller:get_cursor_position()

    self.rendered_bytes = #(self.completion and self.completion.content or "")
    local edit, lines
    if self.accepted_all then
        lines = {}
    elseif self:is_verbatim() then
        self.trace_snapshot = trace_patch.literal(self.trace_snapshot, self.bufnr, cursor, self.completion and self.completion.content or "")
        local text = self:prediction_text()
        lines = text == "" and {} or edit_alignment.split_lines(text)
    else
        edit = pending_edit(self, cursor)
        lines = edit and edit.insertion_lines or {}
    end
    self.line_edit = edit
    self.insertion_line_base0 = edit and edit.insertion_line_base0
    self.insertion_col_base0 = edit and edit.insertion_col_base0
    self.replace_start_line_base0 = edit and edit.replace_start_line_base0
    self.replace_start_col_base0 = edit and edit.replace_start_col_base0
    self.replace_end_line_base0 = edit and edit.replace_end_line_base0
    self.replace_end_col_base0 = edit and edit.replace_end_col_base0
    self.first_line = lines[1] or ""
    if self.partial then self.first_line = self.first_line:sub(#self.partial.prefix + 1) end
    self.rest_of_lines = vim.list_slice(lines, 2)
    self.has_prediction = #lines > 0 or self.replace_end_line_base0 ~= nil
    if self.partial and self.remaining == "" and self.partial.prefix ~= "" then self.has_prediction = false end
    self.rendered_tick = vim.api.nvim_buf_get_changedtick(self.bufnr)
    if self.has_prediction then
        self.started_content = true
    end
    return
end

function Prediction:fix_fim_and_redraw_extmarks()
    if self.abandoned or vim.api.nvim_get_current_buf() ~= self.bufnr then return end
    self:clear_extmarks()

    local controller = CursorController:new()
    local cursor = controller:get_cursor_position()

    -- * show failures above the cursorline
    if #self.failures > 0 then
        -- currently only one failure message but I designed this to handle more than one
        local virt_lines = {}
        for _, failure in ipairs(self.failures) do
            local lines = split_lines(failure)
            for _, line in ipairs(lines) do
                table.insert(virt_lines, { { line, HLGroups.EXPLAIN_ERROR } })
            end
        end
        vim.api.nvim_buf_set_extmark(
            self.bufnr,
            extmarks_ns_id,
            cursor.line_base0,
            -- TODO if we only match part of prefix... we shouldn't highlight all of it! rare but still support this?
            0, -- start from beginning of line
            {
                virt_lines_above = true,
                virt_lines = virt_lines,
                -- hl_eol = false,
            }
        )
        -- allow to continue showing prediction even if a failure is present
    end

    -- FYI must call before building extmarks (if needed strips duplicate prefix)
    self:fim_fixes()
    if not self.has_prediction then
        if self.remaining ~= nil then
            -- quick hack to make sure we don't go back to showing reasoning after full accept
            --  TODO fix this to not be so hacky (name wise)
            --     TODO differentiate when fully accepted and just reset at that point!
            return
        end
        if self.started_content then
            -- content was shown already; don't regress back to reasoning when
            -- a streaming fence-strip momentarily empties the prediction
            return
        end
        if self:get_reasoning() == "" then
            return
        end
        -- * thinking dots
        self.first_line = dots:get_still_thinking_message(self.start_time)

        -- show reasoning (kinda fun to see! slower models this might make it palatable)
        -- maybe a runtime toggle so if I crank up level of thinking in gptoss (or use slower or verbose thinker model)
        -- then in that case I see thinking?
        --  heck maybe model specific + reasoning level (i.e. gptoss off/low do not show, medium/high show)? glm4.7/qwen3.6 show
        local reasoning = self:get_reasoning()
        self.rest_of_lines = split_lines(reasoning)

        -- Build reasoning virtual lines with different highlight group
        local reasoning_virt_lines = {}
        for i, line in ipairs(self.rest_of_lines) do
            table.insert(reasoning_virt_lines, { { line, HLGroups.PREDICTION_REASONING } })
        end

        -- Set reasoning extmarks with different highlight
        vim.api.nvim_buf_set_extmark(self.bufnr, extmarks_ns_id, cursor.line_base0, cursor.col_base0, -- 0-indexed
            {
                virt_text = { { self.first_line, HLGroups.PREDICTION_THINKING } },
                virt_lines = reasoning_virt_lines,
                virt_text_pos = "inline",
            })
        return
    end

    local virt_lines = {}
    for i, line in ipairs(self.rest_of_lines) do
        table.insert(virt_lines, { { line, HLGroups.PREDICTION_TEXT } })
    end

    if self.line_edit then
        local row = self.insertion_line_base0
        if not self.replace_end_line_base0 then
            -- Attach above the following line, or below the last line at EOF.
            local eof = row == vim.api.nvim_buf_line_count(self.bufnr)
            table.insert(virt_lines, 1, { { self.first_line, HLGroups.PREDICTION_TEXT } })
            vim.api.nvim_buf_set_extmark(self.bufnr, extmarks_ns_id, eof and row - 1 or row, 0,
                { virt_lines = virt_lines, virt_lines_above = not eof })
            return
        end

        -- Diff only the span acceptance replaces. Anchors and unchanged
        -- context stay visible in the buffer exactly once.
        local before = vim.api.nvim_buf_get_lines(self.bufnr, row, self.replace_end_line_base0, true)
        local preview = diff_lines(before, self.line_edit.insertion_lines)
        self.conceal_window = vim.api.nvim_get_current_win()
        self._original_conceallevel = vim.wo.conceallevel
        self._original_concealcursor = vim.wo.concealcursor
        vim.wo.conceallevel = 2
        vim.wo.concealcursor = "nvic"
        for i, original in ipairs(before) do
            vim.api.nvim_buf_set_extmark(self.bufnr, extmarks_ns_id, row + i - 1, 0, {
                end_col = #original, conceal = "",
                virt_text = preview[i], virt_text_pos = "overlay",
                virt_lines = i == #before and vim.list_slice(preview, i + 1) or nil,
            })
        end
        return
    end

    -- Literal FIM and Markdown splices are inline at the cursor.
    local first_line_virt_text = { { self.first_line, HLGroups.PREDICTION_TEXT } }
    vim.api.nvim_buf_set_extmark(self.bufnr, extmarks_ns_id, cursor.line_base0, cursor.col_base0, -- 0-indexed
        {
            virt_text = first_line_virt_text,
            virt_lines = virt_lines,
            virt_text_pos = "inline",
        })
end

function Prediction:clear_extmarks()
    if vim.api.nvim_buf_is_valid(self.bufnr) then
        vim.api.nvim_buf_clear_namespace(self.bufnr, extmarks_ns_id, 0, -1)
    end
    if self.conceal_window and vim.api.nvim_win_is_valid(self.conceal_window) then
        local options = vim.wo[self.conceal_window]
        options.conceallevel = self._original_conceallevel
        options.concealcursor = self._original_concealcursor
    end
    self.conceal_window = nil
end

function Prediction:mark_as_abandoned()
    self.abandoned = true
end

function Prediction:insert_accepted(insert_lines)
    self.skip_text_changed_from_accept_suggestion = true
    local controller = CursorController:new()

    -- * Determine the edit position. If we have a replacement span, replace the
    --   buffer lines in that span with the accepted text. Otherwise insert at
    --   the aligned position (fall back to cursor when no position is known,
    --   e.g. after a partial accept).
    local insert_line_base0 = self.insertion_line_base0
    local insert_col_base0 = self.insertion_col_base0
    if insert_line_base0 == nil then
        local cursor = controller:get_cursor_position()
        insert_line_base0 = cursor.line_base0
        insert_col_base0 = cursor.col_base0
    end

    if self.line_edit then
        vim.api.nvim_buf_set_lines(self.bufnr, insert_line_base0,
            self.replace_end_line_base0 or insert_line_base0, true, insert_lines)
        self.line_edit = nil
    else
        -- * INSERT b/c start == end == cursor position! (nothing to replace)
        vim.api.nvim_buf_set_text(
            self.bufnr, insert_line_base0, insert_col_base0,
            insert_line_base0, insert_col_base0, insert_lines)
    end

    -- * move cursor
    if #insert_lines == 0 then
        vim.api.nvim_win_set_cursor(controller.window_id, { insert_line_base0 + 1, 0 })
        return
    end
    local new_cursor = controller:calc_new_position(
        { line_base0 = self.replace_start_line_base0 or insert_line_base0,
          col_base0 = self.replace_start_col_base0 or insert_col_base0 },
        insert_lines)
    vim.api.nvim_win_set_cursor(controller.window_id, { new_cursor.line_base1, new_cursor.col_base0 }) -- (1,0)-indexed

    -- after accepting, subsequent accepts insert at the (moved) cursor
    self.insertion_line_base0 = nil
    self.insertion_col_base0 = nil
    self.replace_start_line_base0 = nil
    self.replace_start_col_base0 = nil
    self.replace_end_line_base0 = nil
    self.replace_end_col_base0 = nil
end

function Prediction:can_accept()
    return self.has_prediction and not self.abandoned and vim.api.nvim_get_current_buf() == self.bufnr
        and self.rendered_tick == vim.api.nvim_buf_get_changedtick(self.bufnr)
end

-- Commit only the current row of a line edit. Keep the remaining original
-- rows in the buffer until they are explicitly accepted.
local function accept_part(self, word_end)
    if not self:can_accept() then return end
    if not word_end and #self.rest_of_lines == 0 then return self:accept_all() end

    local part = self.first_line:sub(1, word_end or -1)
    if self.line_edit then
        local row = self.insertion_line_base0
        local progress = self.partial or {
            buffer = vim.api.nvim_buf_get_lines(self.bufnr, 0, -1, false),
            cursor = vim.api.nvim_win_get_cursor(0)[1] - 1,
            start = row, rows = 0, replaced = 0, prefix = "",
        }
        if self.replace_end_line_base0 then
            if progress.prefix == "" then progress.replaced = progress.replaced + 1 end
            self.replace_end_line_base0 = row + 1
        end
        local accepted = progress.prefix .. part
        self:insert_accepted({ accepted })
        if not word_end then progress.rows = progress.rows + 1 end
        progress.prefix = word_end and accepted or ""
        self.partial = progress
    else
        -- Raw FIM and Markdown are literal splices at the cursor.
        self:insert_accepted(word_end and { part } or { part, "" })
        self.accepted_at_bytes = self.rendered_bytes
        local rest = table.concat(self.rest_of_lines, "\n")
        if word_end then
            rest = self.first_line:sub(word_end + 1) .. (#self.rest_of_lines > 0 and "\n" or "") .. rest
        end
        self.remaining = rest
    end
    self:fix_fim_and_redraw_extmarks()
end

function Prediction:accept_first_line()
    accept_part(self)
end

function Prediction:accept_first_word()
    if not self:can_accept() then return end
    local _, word_end = self.first_line:find("[_%w]+")
    if word_end == #self.first_line then word_end = nil end
    accept_part(self, word_end)
end

function Prediction:accept_all()
    if not self:can_accept() then return end
    local lines = self.line_edit and self.line_edit.insertion_lines or vim.list_extend({ self.first_line }, self.rest_of_lines)
    self:insert_accepted(lines)
    self.partial = nil
    self.remaining = ""
    self.accepted_all = true
    self:fix_fim_and_redraw_extmarks()
end

return Prediction
