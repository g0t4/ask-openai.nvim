-- testing modules:
require("ask-openai.helpers.test_setup").modify_package_path()
local assert = require 'luassert'
local edit_alignment = require("ask-openai.predictions.edit_alignment")

local function buffer_lines()
    return {
        "def foo():",
        "    result = x + y",
        "    return result",
        "    return x + y",
    }
end

describe("edit_alignment.strip_fences", function()
    it("strips a leading and trailing fence", function()
        assert.are_same({ "code" }, edit_alignment.strip_fences({ "```lua", "code", "```" }))
    end)

    it("leaves a partial fence alone", function()
        assert.are_same({ "```lua" }, edit_alignment.strip_fences({ "```lua" }))
    end)
end)

describe("edit_alignment.find_line_in_buffer", function()
    local lines = buffer_lines()

    it("finds an exact match near the cursor", function()
        -- cursor on line 3 (base0), look for "    return result" (base0 2)
        assert.equal(2, edit_alignment.find_line_in_buffer("    return result", lines, 3, 10))
    end)

    it("returns nil when there is no match", function()
        assert.is_nil(edit_alignment.find_line_in_buffer("    return zzz", lines, 3, 10))
    end)
end)

describe("edit_alignment.align", function()
    it("extracts a delta after a verbatim anchor", function()
        -- cursor at start of line "    return x + y" (base0 3)
        -- model repeats the anchor line then adds a new line
        local edit = edit_alignment.align(
            "    return x + y\n    return x * y",
            buffer_lines(), 3, 0)
        assert.is_not_nil(edit)
        assert.equal(3, edit.anchor_line_base0)
        assert.equal(4, edit.insertion_line_base0)
        assert.equal(0, edit.insertion_col_base0)
        assert.are_same({ "    return x * y" }, edit.insertion_lines)
    end)

    it("handles a fenced completion", function()
        local edit = edit_alignment.align(
            "```lua\n    return x + y\n    return x * y\n```",
            buffer_lines(), 3, 0)
        assert.is_not_nil(edit)
        assert.equal(3, edit.anchor_line_base0)
        assert.are_same({ "    return x * y" }, edit.insertion_lines)
    end)

    it("drops an echo of unchanged trailing context", function()
        -- model repeats the anchor line, adds a line, then echoes the next buffer line
        local edit = edit_alignment.align(
            "    return x + y\n    return x * y\n    return x + y",
            buffer_lines(), 3, 0)
        assert.is_not_nil(edit)
        assert.are_same({ "    return x * y" }, edit.insertion_lines)
    end)

    it("keeps the cursor anchor intact even at EOF", function()
        local lines = {
            "def foo():",
            "    result = x + y",
            "    return x + y",
        }
        -- cursor mid-line: "    return " with cursor before "x + y"
        local edit = edit_alignment.align(
            "    return x + y\n    return x * y",
            lines, 2, 12)
        assert.is_not_nil(edit)
        assert.equal(2, edit.anchor_line_base0)
        assert.equal(3, edit.insertion_line_base0)
        assert.equal(0, edit.insertion_col_base0)
        assert.are_same({ "    return x * y" }, edit.insertion_lines)
    end)

    it("inserts a new line after the anchor when the anchor is above the cursor", function()
        local lines = {
            "def foo():",
            "    result = x + y",
            "    return result",
        }
        -- cursor on the last line; anchor is the line above (base0 1)
        local edit = edit_alignment.align(
            "    result = x + y\n    result = x * y",
            lines, 2, 0)
        assert.is_not_nil(edit)
        assert.equal(1, edit.anchor_line_base0)
        assert.equal(2, edit.insertion_line_base0)
        assert.are_same({ "    result = x * y" }, edit.insertion_lines)
    end)

    it("returns nil when no anchor is found", function()
        local edit = edit_alignment.align(
            "    return zzz\n    return qqq",
            buffer_lines(), 3, 0)
        assert.is_nil(edit)
    end)

    it("handles a noisy completion: fence + prefix echo + trailing newline", function()
        local lines = {
            "def foo():",
            "    result = x + y",
            "    return result",
        }
        -- cursor at the start of the last line; the model echoes the line above
        -- as an anchor, wraps everything in a fence, and adds a trailing newline
        local edit = edit_alignment.align(
            "```python\n    result = x + y\n    result = x * y\n```\n",
            lines, 2, 0)
        assert.is_not_nil(edit)
        assert.equal(1, edit.anchor_line_base0)
        assert.equal(2, edit.insertion_line_base0)
        assert.equal(0, edit.insertion_col_base0)
        assert.are_same({ "    result = x * y" }, edit.insertion_lines)
    end)

    it("trims leading echoes of unchanged context before the change", function()
        local lines = {
            "function print_sign(number):",
            "    if number > 0 then",
            "        print(\"Positive\")",
            "    ",
            "    end",
        }
        -- cursor on the indented blank line (base0 3), after the 4-space indent
        local edit = edit_alignment.align(
            "    if number > 0 then\n        print(\"Positive\")\n    else\n        print(\"Non-positive\")",
            lines, 3, 4)
        assert.is_not_nil(edit)
        assert.equal(1, edit.anchor_line_base0)
        assert.equal(3, edit.insertion_line_base0)
        assert.equal(0, edit.insertion_col_base0)
        assert.equal(4, edit.replace_end_line_base0)
        assert.are_same({ "    else", "        print(\"Non-positive\")" }, edit.insertion_lines)
    end)

    it("replaces a line when the model echoes trailing context after the edit", function()
        -- Model returns the full sub function with the fix. It echoes the `end`
        -- line after the changed line, so the aligner must detect this as a
        -- replacement (replace `    return b` with `    return a - b`), not an
        -- insertion.
        local lines = {
            "local M = {}",
            "",
            "function M.add(a, b)",
            "    return a + b",
            "end",
            "",
            "function M.sub(a, b)",
            "    return b",
            "end",
            "",
            "",
            "return M",
        }
        -- cursor on the `    return b` line (base0 7), after `    return `
        local edit = edit_alignment.align(
            "function M.sub(a, b)\n    return a - b\nend",
            lines, 7, 12)
        assert.is_not_nil(edit)
        assert.equal(6, edit.anchor_line_base0)
        assert.are_same({ "    return a - b" }, edit.insertion_lines)
        assert.equal(7, edit.replace_start_line_base0)
        assert.equal(0, edit.replace_start_col_base0)
        assert.equal(8, edit.replace_end_line_base0)
        assert.equal(0, edit.replace_end_col_base0)
    end)

    it("handles multi-line context with trailing empty line in completion", function()
        -- Model returns a full block with a trailing newline. The aligner must
        -- ignore the trailing empty line when detecting trailing echoes, and
        -- correctly compute a replacement span for the single changed line.
        local lines = {
            "def _result_to_content(result):",
            "    blocks = []",
            "    blocks.append(",
            "        TextContent(",
            '            type="text",',
            '            name="METADATA",',
            "            text=metadata,",
            "        )",
            "    )",
            "    return blocks",
        }
        -- cursor on the `text=metadata,` line (base0 6), after `            text=`
        local edit = edit_alignment.align(
            "    blocks.append(\n        TextContent(\n            type=\"text\",\n            name=\"METADATA\",\n            text=\"\\n\".join(metadata),\n        )\n    )\n    return blocks\n",
            lines, 6, 19)
        assert.is_not_nil(edit)
        assert.equal(2, edit.anchor_line_base0)
        assert.are_same({ '            text="\\n".join(metadata),' }, edit.insertion_lines)
        assert.equal(6, edit.replace_start_line_base0)
        assert.equal(0, edit.replace_start_col_base0)
        assert.equal(7, edit.replace_end_line_base0)
        assert.equal(0, edit.replace_end_col_base0)
    end)
end)

describe("ambiguous edit boundaries", function()
    it("prefers the longest matching suffix after the consumed prefix", function()
        local edit = edit_alignment.align("start\nkeep\nnew\nend\nafter",
            { "start", "keep", "old", "end", "old2", "end", "after" }, 1, 0)
        assert.equal(2, edit.replace_start_line_base0)
        assert.equal(5, edit.replace_end_line_base0)
        assert.same({ "new" }, edit.insertion_lines)
    end)

    it("does not consume a distant repeated end as a deletion boundary", function()
        local lines = { "start" }
        for _ = 1, 50 do table.insert(lines, "unrelated") end
        table.insert(lines, "end")
        local edit = edit_alignment.align("start\nnew\nend", lines, 0, 0)
        assert.is_nil(edit.replace_end_line_base0)
        assert.same({ "new", "end" }, edit.insertion_lines)
    end)

    it("ignores whitespace-only anchors and an unchanged response's final terminator", function()
        assert.is_nil(edit_alignment.align("  \nnew", { "  ", "old" }, 0, 0))
        local edit = edit_alignment.align("a\nb\n", { "a", "b" }, 0, 0)
        assert.same({}, edit.insertion_lines)
        assert.is_nil(edit.replace_end_line_base0)
    end)
end)
