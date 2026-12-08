require('ask-openai.helpers.testing')
local cmp_slash_commands = require("ask-openai.frontends.context.cmp_slash_commands")
local skills = require("ask-openai.frontends.skills")
local describe = require("devtools.tests.describe")
local CompletionItemKind = vim.lsp.protocol.CompletionItemKind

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

local function item_by_label(items, label)
    for _, item in ipairs(items) do
        if item.label == label then
            return item
        end
    end
    return nil
end

describe("cmp slash commands source", function()
    local previous_skills

    before_each(function()
        previous_skills = skills.cached_skill_slash_commands
        skills.cached_skill_slash_commands = { "my_skill" }
    end)

    after_each(function()
        skills.cached_skill_slash_commands = previous_skills
    end)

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

    it("differentiates skill commands from other injections", function()
        local skill_item = item_by_label(complete_items("/my"), "/my_skill")
        assert.is_not_nil(skill_item, "missing /my_skill")
        assert.are_equal(CompletionItemKind.Class, skill_item.kind)
        assert.are_equal(" ", skill_item.cmp.icon)
        -- kind text column is hidden (cmp renders cmp.kind_text when present)
        assert.are_equal("", skill_item.cmp.kind_text)
        assert.are_equal("skill", skill_item.labelDetails.detail)

        local command_item = item_by_label(complete_items("/cwd"), "/cwd")
        assert.is_not_nil(command_item)
        assert.are_equal(CompletionItemKind.Function, command_item.kind)
        assert.are_equal(" ", command_item.cmp.icon)
        assert.are_equal("", command_item.cmp.kind_text)
        assert.is_nil(command_item.labelDetails)
    end)
end)
