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

-- FYI cmp ships no default insert-mode keys, so the AskAgentInput menu needs an
-- explicit mapping table; these tests pin the keys (and the ones we must NOT
-- steal). NB: cmp is NOT requireable in the busted environment (lazy.nvim only
-- loads it on InsertEnter), so a fake cmp module stands in -- the assertions are
-- about WHICH keys we register, not about cmp's behavior.
---@return table fake cmp module with the pieces M.completion_mappings uses
local function fake_cmp()
    ---@param name string
    ---@return fun(...) table
    local function recorded(name, calls)
        return function(...)
            calls[name] = (calls[name] or 0) + 1
            return { __fake_mapping = name }
        end
    end

    local calls = {}
    return {
        calls = calls,
        visible = function()
            return false
        end,
        mapping = setmetatable({
            select_next_item = recorded("select_next_item", calls),
            select_prev_item = recorded("select_prev_item", calls),
            confirm = recorded("confirm", calls),
            abort = recorded("abort", calls),
            scroll_docs = recorded("scroll_docs", calls),
            complete = recorded("complete", calls),
        }, {
            -- cmp.mapping(function(fallback) ... end) is also valid
            __call = function(_, fn)
                return { __fake_function_mapping = fn }
            end,
        }),
    }
end

describe("cmp slash commands completion mappings", function()
    it("maps <Tab>/<S-Tab> to move through the menu", function()
        local cmp_stub = fake_cmp()
        local mappings = cmp_slash_commands.completion_mappings(cmp_stub)
        assert.is_table(mappings["<Tab>"])
        assert.is_table(mappings["<S-Tab>"])
    end)

    it("maps accept, dismiss, big jumps and doc scrolling", function()
        local cmp_stub = fake_cmp()
        local mappings = cmp_slash_commands.completion_mappings(cmp_stub)
        for _, key in ipairs({ "<C-y>", "<C-e>", "<C-n>", "<C-p>", "<C-D>", "<C-U>", "<C-b>", "<C-f>", "<C-Space>" }) do
            assert.is_table(mappings[key], "missing mapping for " .. key)
        end
    end)

    it("does not steal <CR>, <Up>/<Down> or <C-d>/<C-u>", function()
        -- <CR> submits the message (and is menu-aware in agents/frontend.lua);
        -- <Up>/<Down> move the cursor in a multi-line prompt;
        -- <C-d>/<C-u> are delete-word / delete-to-line-start in insert mode
        local cmp_stub = fake_cmp()
        local mappings = cmp_slash_commands.completion_mappings(cmp_stub)
        for _, key in ipairs({ "<CR>", "<Up>", "<Down>", "<C-d>", "<C-u>" }) do
            assert.is_nil(mappings[key], "must not map " .. key)
        end
    end)
end)

-- the menu-aware <CR>/<C-c> in AskAgentInput go through these two helpers
describe("cmp slash commands menu helpers", function()
    -- NB `package.loaded["cmp"] = false` (not nil) is how Lua signals "require
    -- failed"; nil would drop the cache and let the loader try again
    local previous_cmp = package.loaded["cmp"]

    after_each(function()
        package.loaded["cmp"] = previous_cmp
    end)

    it("reports nothing to do when cmp is not installed", function()
        package.loaded["cmp"] = false
        assert.is_false(cmp_slash_commands.is_completion_menu_visible())
        assert.is_false(cmp_slash_commands.accept_selected_completion())
        assert.is_false(cmp_slash_commands.dismiss_completion_menu())
    end)

    it("accepts and dismisses via the stubbed cmp module", function()
        local confirm_call_count = 0
        local abort_call_count = 0
        local is_menu_visible = false
        package.loaded["cmp"] = {
            visible = function()
                return is_menu_visible
            end,
            confirm = function()
                confirm_call_count = confirm_call_count + 1
            end,
            abort = function()
                abort_call_count = abort_call_count + 1
            end,
        }

        -- menu closed: helpers do nothing and report unhandled
        assert.is_false(cmp_slash_commands.accept_selected_completion())
        assert.is_false(cmp_slash_commands.dismiss_completion_menu())
        assert.are_equal(0, confirm_call_count)
        assert.are_equal(0, abort_call_count)

        -- menu open: helpers act and report handled
        is_menu_visible = true
        assert.is_true(cmp_slash_commands.accept_selected_completion())
        assert.are_equal(1, confirm_call_count)
        assert.is_true(cmp_slash_commands.dismiss_completion_menu())
        assert.are_equal(1, abort_call_count)
    end)
end)
