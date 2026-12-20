-- Record the proposed splice, before partial acceptance narrows it. Emit a
-- single unified hunk so repeated lines cannot move the edit to another row.
local M = {}
local context = 10

local function snapshot(buffer, first, stop, lines)
    local start = math.max(0, first - context)
    return {
        start = start,
        leading = vim.list_slice(buffer, start + 1, first),
        before = vim.list_slice(buffer, first + 1, stop),
        after = lines,
        trailing = vim.list_slice(buffer, stop + 1, math.min(#buffer, stop + context)),
    }
end

function M.aligned(buffer, edit)
    if not edit then return nil end
    local first = edit.insertion_line_base0
    return snapshot(buffer, first, edit.replace_end_line_base0 or first, edit.insertion_lines)
end

-- Literal completions splice bytes into a line. Keep the original cursor
-- and context across word/line accepts, even as the buffer changes.
function M.literal(original, bufnr, cursor, content)
    if not original then
        local row = cursor.line_base0
        local start = math.max(0, row - context)
        local window = vim.api.nvim_buf_get_lines(bufnr, start, row + context + 1, false)
        original = snapshot(window, row - start, row - start + 1, {})
        original.start = start
        original.col = cursor.col_base0
    end
    original.content = content
    return original
end

local function range(start, length)
    return string.format("%d,%d", start + (length > 0 and 1 or 0), length)
end

---@param prediction Prediction
function M.record(prediction)
    local snapshot = prediction.trace_snapshot
    local content = prediction.completion and prediction.completion.content or ""
    local record = { type = "patch", title = "Prediction" }
    if content == "" then
        record.summary = "No completion text"
    elseif not snapshot then
        record.summary = "No matching anchor"
    else
        local s = snapshot
        local after = s.after
        if s.col then
            local line = s.before[1]
            after = vim.split(line:sub(1, s.col) .. s.content .. line:sub(s.col + 1), "\n", { plain = true })
        end
        if vim.deep_equal(s.before, after) then
            record.summary = "No changes"
        else
            local n = #s.leading + #s.trailing
            -- Keep the lexer hint without leaking directories or injecting header lines.
            local name = prediction.trace_filename:gsub("%c", "_")
            if name == "" then name = "buffer" end
            local rows = { "--- a/" .. name, "+++ b/" .. name,
                string.format("@@ -%s +%s @@", range(s.start, n + #s.before), range(s.start, n + #after)) }
            local function append(prefix, lines)
                for _, line in ipairs(lines) do rows[#rows + 1] = prefix .. line end
            end
            append(" ", s.leading)
            append("-", s.before)
            append("+", after)
            append(" ", s.trailing)
            record.patch = table.concat(rows, "\n") .. "\n"
        end
    end
    return record
end

return M
