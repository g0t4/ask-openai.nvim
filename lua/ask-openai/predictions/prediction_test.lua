-- testing modules:
require("ask-openai.helpers.test_setup").modify_package_path()
local assert = require 'luassert'
local buffers = require('devtools.tests.buffers')
local Prediction = require("ask-openai.predictions.prediction")

describe("Prediction with a live completion", function()
    it("keeps the aligned remainder and any unseen suffix across accepts without editing the trace", function()
        local completion = require("ask-openai.backends.accumulated_completion").new()
        local wrapped = require("ask-openai.backends.sse_wrapped")
        local buf = buffers.new_buffer_with_lines({ "def add(x, y):", "" })
        vim.api.nvim_win_set_cursor(0, { 2, 0 })
        local pred = Prediction.new({ bufnr = buf })
        pred.completion = completion
        local function inserted()
            return vim.api.nvim_buf_get_lines(buf, 1, -1, true)
        end

        local first = "def add(x, y):\n    return x"
        completion:add_sse(wrapped.new({ choices = { { delta = { content = first } } } }))
        pred:fim_fixes()
        -- Another chunk has arrived but has not been drawn yet.
        local suffix = " + y\n    # café  "
        completion:add_sse(wrapped.new({ choices = { { delta = { content = suffix } } } }))
        pred:accept_first_word()
        assert.same({ "    return" }, inserted())
        assert.equal(" x" .. suffix, pred:prediction_text())
        pred:accept_first_line()
        assert.same({ "    return x + y" }, inserted())
        assert.equal("    # café  ", pred:prediction_text())
        pred:accept_all()
        assert.same({ "    return x + y", "    # café  " }, inserted())
        assert.equal("", pred:prediction_text())
        assert.equal(first .. suffix, completion.content)
    end)
end)

describe("preview and acceptance use the same edit", function()
    local function preview(lines, row, text, kind)
        local buf = buffers.new_buffer_with_lines(lines)
        vim.api.nvim_win_set_cursor(0, { row, 0 })
        local p = Prediction.new({ bufnr = buf })
        p.completion = { completion_type = kind or "chat", content = text }
        p:fix_fim_and_redraw_extmarks()
        return p
    end

    local function accept(p)
        p:accept_all()
        return vim.api.nvim_buf_get_lines(p.bufnr, 0, -1, false)
    end

    it("inserts between adjacent anchors without joining or replacing either one", function()
        local p = preview({ "a", "b" }, 1, "a\n  café  \nb")
        assert.is_nil(p.replace_start_line_base0)
        assert.same({ "a", "  café  ", "b" }, accept(p))
    end)

    it("shows the changed span once, excluding leading and trailing context", function()
        local p = preview({ "a", "keep", "old", "end" }, 1, "a\nkeep\nnew\nend")
        local marks = vim.api.nvim_buf_get_extmarks(p.bufnr, vim.api.nvim_create_namespace("ask-universal"),
            0, -1, { details = true })
        assert.equals(1, #marks)
        assert.equals(2, marks[1][2])
        assert.same({ { "old", "diffRemoved" }, { "new", "diffAdded" } }, marks[1][4].virt_text)
        assert.same({ "a", "keep", "new", "end" }, accept(p))
    end)

    it("deletes the anchored range without leaving a blank line", function()
        local p = preview({ "a", "old", "end" }, 2, "a\nend")
        assert.same({ "a", "end" }, accept(p))
    end)

    it("reuses autoindent without doubling it", function()
        local p = preview({ "a", "    " }, 2, "a\n    return 1")
        assert.same({ "a", "    return 1" }, accept(p))
    end)

    it("appends a line after an EOF anchor", function()
        local p = preview({ "a" }, 1, "a\nb")
        assert.same({ "a", "b" }, accept(p))
    end)

    it("keeps raw FIM whitespace and backticks at the cursor", function()
        local p = preview({ "suffix" }, 1, "  `x` \n  ", "raw")
        assert.same({ "  `x` ", "  suffix" }, accept(p))
    end)

    it("keeps unaccepted rows and consumes a late trailing anchor as context", function()
        local p = preview({ "a", "old", "more", "end" }, 2, "a\nnew text\nnext")
        p:accept_first_word()
        assert.same({ "a", "new", "old", "more", "end" }, vim.api.nvim_buf_get_lines(p.bufnr, 0, -1, false))
        p.completion.content = p.completion.content .. "\nend"
        p:fix_fim_and_redraw_extmarks()
        p:accept_first_line()
        assert.same({ "a", "new text", "old", "more", "end" }, vim.api.nvim_buf_get_lines(p.bufnr, 0, -1, false))
        assert.same({ "a", "new text", "next", "end" }, accept(p))
    end)

    it("leaves later rows untouched on a partial multiline replacement", function()
        local p = preview({ "a", "old", "more", "end" }, 2, "a\nnew text\nnext\nend")
        p:accept_first_word()
        assert.same({ "a", "new", "more", "end" }, vim.api.nvim_buf_get_lines(p.bufnr, 0, -1, false))
        p:accept_first_line()
        assert.same({ "a", "new text", "more", "end" }, vim.api.nvim_buf_get_lines(p.bufnr, 0, -1, false))
        assert.same({ "a", "new text", "next", "end" }, accept(p))
    end)

    it("refuses to apply a stale replacement after a buffer edit", function()
        local p = preview({ "a", "old", "end" }, 2, "a\nnew\nend")
        vim.api.nvim_buf_set_lines(p.bufnr, 1, 2, true, { "typed" })
        assert.same({ "a", "typed", "end" }, accept(p))
        p:clear_extmarks()
    end)
end)

describe("literal FIM inserts", function()
    for _, case in ipairs({
        { "    tail", 4, "    return x", "        return xtail" },
        { "    tail", 4, "x", "    xtail" },
        { "    tail", 4, "        nested", "            nestedtail" },
        { "    tail", 4, "", "    tail" },
        { "xyz", 0, "  ", "  xyz" },
        { "aéz", 3, "  x ", "aé  x z" },
    }) do
        it("splices bytes exactly at column " .. case[2] .. " for " .. vim.inspect(case[3]), function()
            local buf = buffers.new_buffer_with_lines({ case[1] })
            vim.api.nvim_win_set_cursor(0, { 1, case[2] })
            local p = Prediction.new({ bufnr = buf })
            p.completion = { completion_type = "raw", content = case[3] }
            p:fix_fim_and_redraw_extmarks()
            p:accept_all()
            assert.same({ case[4] }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
        end)
    end
end)
