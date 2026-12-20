require("ask-openai.helpers.test_setup").modify_package_path()
local buffers = require("devtools.tests.buffers")
local Prediction = require("ask-openai.predictions.prediction")
local trace = require("ask-openai.predictions.trace_patch")

describe("Prediction trace patch", function()
    local function preview(lines, row, text, col, path)
        local buf = buffers.new_buffer_with_lines(lines)
        if path then vim.api.nvim_buf_set_name(buf, path) end
        vim.api.nvim_win_set_cursor(0, { row, col or 0 })
        local p = Prediction.new({ bufnr = buf })
        p.completion = { completion_type = col and "raw" or "chat", content = text }
        p:fim_fixes()
        return p
    end

    local record = trace.record

    it("keeps just the original basename in both headers after buffer deletion", function()
        local p = preview({ "a", "old", "end" }, 2, "a\nnew\nend", nil, vim.fn.tempname() .. "/my file.lua")
        vim.api.nvim_buf_delete(p.bufnr, { force = true })
        assert.matches("--- a/my file.lua\n+++ b/my file.lua\n@@", record(p).patch, 1, true)
    end)

    it("keeps control characters out of literal prediction headers", function()
        local p = preview({ "ab" }, 1, "x", 1, vim.fn.tempname() .. "/bad\nname.py")
        assert.matches("--- a/bad_name.py\n+++ b/bad_name.py\n@@", record(p).patch, 1, true)
    end)

    it("captures the full suggestion across partial accepts and a late anchor", function()
        local p = preview({ "a", "old", "end" }, 2, "a\n  café foo")
        p:accept_first_word()
        p.completion.content = p.completion.content .. "  \nend"
        p:fim_fixes()
        p:accept_all()
        assert.equals("--- a/buffer\n+++ b/buffer\n@@ -1,3 +1,3 @@\n a\n-old\n+  café foo  \n end\n", record(p).patch)
    end)

    it("records literal byte splices across accepts, preserving suffix and blank lines", function()
        local p = preview({ "éX" }, 1, "foo bar\n\n", 2)
        p:accept_first_word()
        assert.equals("--- a/buffer\n+++ b/buffer\n@@ -1,1 +1,3 @@\n-éX\n+éfoo bar\n+\n+X\n", record(p).patch)
    end)

    it("keeps the selected location when inserting repeated lines and deleting", function()
        local p = preview({ "a", "b" }, 1, "a\nx\nb")
        assert.matches("@@ -1,2 +1,3 @@\n a\n+x\n b\n", record(p).patch, 1, true)
        p = preview({ "a", "old", "b" }, 2, "a\nb")
        assert.matches("@@ -1,3 +1,2 @@\n a\n-old\n b\n", record(p).patch, 1, true)
    end)

    it("uses absolute hunk coordinates with bounded context", function()
        local lines = {}
        for i = 1, 50 do lines[i] = tostring(i) end
        local patch = record(preview(lines, 25, "24\nnew\n26")).patch
        assert.matches("@@ -15,21 +15,21 @@\n 15\n", patch, 1, true)
        assert.matches(" 35\n$", patch)
    end)

    it("distinguishes no change, no match and empty output", function()
        assert.equals("No changes", record(preview({ "a", "b" }, 1, "a\nb")).summary)
        assert.equals("No matching anchor", record(preview({ "a" }, 1, "missing")).summary)
        assert.equals("No completion text", record(preview({ "a" }, 1, "")).summary)
    end)
end)
