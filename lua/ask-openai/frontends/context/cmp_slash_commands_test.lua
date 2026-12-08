require('ask-openai.helpers.testing')
local cmp_slash_commands = require("ask-openai.frontends.context.cmp_slash_commands")
local describe = require("devtools.tests.describe")

---@param cursor_before_line string
---@param cursor_after_line? string
---@return cmp.Item[]
local function complete_items(cursor_before_line, cursor_after_line)
    local source = cmp_slash_commands.source.new()
    local items
    source:complete({
        context = {
            cursor_before_line = cursor_before_line,
            cursor_after_line = cursor_after_line or "",
        },
    }, function(result) items = result end)
    return items
end

local function labels(items)
    local result = {}
    for _, item in ipairs(items) do
        table.insert(result, item.label)
    end
    table.sort(result)
    return result
end

describe("cmp slash commands source", function()
    it("offers static commands for a bare slash", function()
        local result = labels(complete_items("/"))
        assert.is_true(vim.tbl_contains(result, "/cwd"), "missing /cwd in " .. vim.inspect(result))
        assert.is_true(vim.tbl_contains(result, "/dotfiles"), "missing /dotfiles in " .. vim.inspect(result))
        assert.is_true(vim.tbl_contains(result, "/ask-openai.nvim"), "missing /ask-openai.nvim in " .. vim.inspect(result))
    end)

    it("filters candidates by the typed prefix", function()
        local result = labels(complete_items("/cw"))
        assert.same({ "/cwd" }, result)
    end)

    it("keeps the leading slash in the item word so insertion replaces the prefix", function()
        local items = complete_items("/cw")
        assert.are_equal(1, #items)
        assert.are_equal("/cwd", items[1].word)
    end)

    it("offers nothing without a slash prefix (no full-list popup)", function()
        assert.same({}, complete_items("hello "))
        assert.same({}, complete_items(""))
    end)

    it("filters a slash typed after other text", function()
        -- "/dotfiles" (and any /dot* skill commands) after other text still works
        local result = labels(complete_items("look at /dot"))
        assert.is_true(vim.tbl_contains(result, "/dotfiles"), "missing /dotfiles in " .. vim.inspect(result))
        for _, candidate in ipairs(result) do
            assert.is_true(candidate:match("^/dot") ~= nil, "unexpected candidate " .. candidate)
        end
    end)
end)
