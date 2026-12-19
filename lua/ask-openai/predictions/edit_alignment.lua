--- Align a model's edit-prediction completion against the current buffer to
--- extract the delta (the genuinely new lines) and where they should insert.
---
--- The edit-prediction contract asks the model to reproduce at least one
--- verbatim context line (an "anchor") immediately before the lines it wants
--- to change. The aligner:
---   1. strips leading/trailing code fences,
---   2. finds the first completion line that exactly matches a buffer line
---      near the cursor (the anchor),
---   3. collects the completion lines after the anchor,
---   4. drops leading/trailing lines that verbatim repeat the buffer lines
---      right after the anchor (so echoes of unchanged context are not
---      re-inserted),
---   5. positions the edit after the unchanged lines, computing a replacement span when
---      the delta replaces existing buffer lines rather than inserting.
---
--- Because the model leads with a verbatim anchor, this is robust to the
--- prefix-echo and fence noise that made the old FIM path brittle.
---
--- @class EditAlignment
local M = {}

---@class EditAligned
---@field anchor_line_base0 integer -- buffer line where the anchor matched
---@field insertion_line_base0 integer -- buffer line to insert at
---@field insertion_col_base0 integer -- buffer column to insert at
---@field insertion_lines string[] -- the new lines to insert
---@field replace_start_line_base0? integer -- buffer line to replace from (nil = pure insert)
---@field replace_start_col_base0? integer -- buffer column to replace from
---@field replace_end_line_base0? integer -- buffer line to replace to (exclusive)
---@field replace_end_col_base0? integer -- buffer column to replace to (exclusive)

--- Split text into lines, preserving empty lines.
--- @param text string
--- @return string[]
function M.split_lines(text)
    return vim.split(text, "\n", { plain = true })
end

--- Drop a leading ```fence line and a trailing ```fence line (if present).
--- A fence line is only stripped when more content follows/ precedes it, so a
--- lone or partial fence (still streaming) is left alone.
--- @param lines string[]
--- @return string[]
function M.strip_fences(lines)
    local stripped = {}
    for _, line in ipairs(lines) do
        table.insert(stripped, line)
    end
    -- leading fence: first line is exactly "```" or "```lang" with content after
    if #stripped > 1 and stripped[1]:match("^```%S*$") then
        table.remove(stripped, 1)
    end

    -- trailing fence: last line is exactly "```", possibly followed by blank
    -- lines (e.g. a trailing "\n" after the closing fence). Peek past them.
    local trailing_blanks = 0
    while #stripped > 0 and stripped[#stripped] == "" do
        trailing_blanks = trailing_blanks + 1
        table.remove(stripped, #stripped)
    end
    if #stripped > 0 and stripped[#stripped] == "```" then
        -- remove the fence and discard the trailing blank lines (wrapper noise)
        table.remove(stripped, #stripped)
    else
        -- no trailing fence; restore the blank lines (they may be real content)
        for _ = 1, trailing_blanks do
            table.insert(stripped, "")
        end
    end
    return stripped
end

--- Search the buffer for an exact line match near the cursor, preferring lines
--- close to the cursor (both before and after, alternating).
--- @param line string
--- @param buffer_lines string[]
--- @param cursor_line_base0 integer
--- @param search_radius_base1 integer
--- @return integer? buffer_line_base0
function M.find_line_in_buffer(line, buffer_lines, cursor_line_base0, search_radius_base1)
    search_radius_base1 = search_radius_base1 or 30
    local low = math.max(0, cursor_line_base0 - search_radius_base1)
    local high = math.min(#buffer_lines - 1, cursor_line_base0 + search_radius_base1)
    for offset = 0, search_radius_base1 do
        local before = cursor_line_base0 - offset
        local after = cursor_line_base0 + offset
        if before >= low and buffer_lines[before + 1] == line then
            return before
        end
        if after <= high and after ~= before and buffer_lines[after + 1] == line then
            return after
        end
    end
    return nil
end

--- Find the first completion line that exactly matches a buffer line near the
--- cursor. Returns the anchor's buffer position and its completion index.
--- @param completion_lines string[]
--- @param buffer_lines string[]
--- @param cursor_line_base0 integer
--- @param search_radius_base1 integer
--- @return integer? anchor_buffer_line_base0
--- @return integer? anchor_completion_index_base1
function M.find_anchor(completion_lines, buffer_lines, cursor_line_base0, search_radius_base1)
    for completion_index_base1, line in ipairs(completion_lines) do
        -- empty lines are never useful anchors (they match too many places)
        if line:find("%S") then
            local buffer_line_base0 = M.find_line_in_buffer(
                line, buffer_lines, cursor_line_base0, search_radius_base1)
            if buffer_line_base0 then
                return buffer_line_base0, completion_index_base1
            end
        end
    end
    return nil, nil
end

--- Remove context only outside the changed span. A trailing match cannot
--- reuse the anchor or an already consumed leading line as a replacement end.
function M.trim_repeated_context(delta, buffer, anchor)
    local leading = 0
    while leading < #delta and delta[leading + 1] == buffer[anchor + 2 + leading] do
        leading = leading + 1
    end
    local first = anchor + 1 + leading -- zero-based first editable row
    local last = #delta
    while last > leading and delta[last] == "" do last = last - 1 end

    -- Search near the edit. A distant "end" should never turn an insertion
    -- into a deletion of the rest of the file. Prefer the longest run, then
    -- the closest match. Blank lines alone do not identify a boundary.
    local count, echo = 0, nil
    if last > leading and delta[last]:find("%S") then
        for row = first, math.min(first + 30, #buffer - 1) do
            for n = math.min(last - leading, #buffer - row), count + 1, -1 do
                local i = 0
                while i < n and delta[last - n + 1 + i] == buffer[row + 1 + i] do i = i + 1 end
                if i == n then
                    count, echo = n, row - anchor
                    break
                end
            end
        end
        -- Some models repeat the anchor itself at EOF.
        if count == 0 and delta[last] == buffer[anchor + 1] then count = 1 end
    end
    local lines = {}
    local finish = (count > 0 or last == leading) and last - count or #delta
    for i = leading + 1, finish do lines[#lines + 1] = delta[i] end
    return lines, leading, count, echo
end

--- The chat prompt requests whole lines and uses the cursor only to locate
--- the edit. Raw FIM inserts at the cursor and never enters this aligner.
---@return EditAligned?
function M.align(completion_text, buffer_lines, cursor_line_base0, cursor_col_base0)
    local completion = M.strip_fences(M.split_lines(completion_text))
    local anchor, index = M.find_anchor(completion, buffer_lines, cursor_line_base0)
    if not anchor then return nil end
    local delta = vim.list_slice(completion, index + 1)
    local lines, leading, _, echo = M.trim_repeated_context(delta, buffer_lines, anchor)
    local first = anchor + 1 + leading
    local stop = echo and anchor + echo
    -- Reuse the blank line being edited, including autoindent, when the
    -- model ends without a trailing anchor.
    if not stop and #lines > 0 and first == cursor_line_base0 and buffer_lines[first + 1] and buffer_lines[first + 1]:match("^%s*$") then
        stop = first + 1
    end
    local edit = {
        anchor_line_base0 = anchor,
        insertion_lines = lines,
        insertion_line_base0 = first,
        insertion_col_base0 = 0,
    }
    if stop and stop > first then
        edit.replace_start_line_base0 = first
        edit.replace_start_col_base0 = 0
        edit.replace_end_line_base0 = stop
        edit.replace_end_col_base0 = 0
    end
    return edit
end

return M
