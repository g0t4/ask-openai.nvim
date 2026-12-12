-- Insert-mode slash command completion for the AskAgentInput buffer via nvim-cmp.
--
-- The plugin supplies:
--   * a cmp source ("ask_openai_slash_commands") that reuses
--     prompt_parser.SlashCommandCompletion (static + replacement + skill commands)
--   * buffer-local cmp config applied whenever the AskAgentInput buffer is entered
--
-- The user config must still allow cmp to run in buffers at all, e.g. from a
-- global `cmp.setup({ enabled = function() ... end })`, permit the AskAgentInput
-- buffer (`global` wins over `buffer` config for `enabled` in nvim-cmp).
--
-- FYI nvim-cmp is an optional dependency: everything degrades gracefully when
-- it is not installed.

local prompt_parser = require("ask-openai.frontends.context.prompt_parser")
local skills = require("ask-openai.frontends.skills")

local M = {}

M.source_name = "ask_openai_slash_commands"

-- Lua pattern: matches "/yanks", "/ask-openai.nvim", "/WIP_template", and a bare "/"
local slash_word_lua_pattern = "/[%w._-]*"
-- Vim (very-magic) regex for the SAME word: cmp wraps get_keyword_pattern()
-- result in `\%(<pattern>\)\m$` to compute the completion offset, so a Lua
-- pattern here silently breaks completion (offset == cursor.col => no items).
local slash_word_vim_pattern = [[/[-_[:alnum:].]*]]

local CompletionItemKind = vim.lsp.protocol.CompletionItemKind

-- menu icons (Nerd Font); the rest of the visual differentiation is:
--   skills:   kind=Class   (CmpItemKindClassIcon highlight)   + icon + "skill" menu text
--   others:   kind=Function (CmpItemKindFunctionIcon highlight) + icon
-- kind TEXT column is hidden (kind_text = "" on every item: cmp collapses the
-- column when all items are empty); kind itself still drives the icon's
-- highlight group, which is what differentiates the two categories.
local icons = {
    skill = " ",
    command = " ",
}

---@param command string slash command including the leading "/"
---@return boolean
local function is_skill_command(command)
    -- skills are registered by bare name (no leading "/"), see skills.get_skill_slash_commands
    local skill_name = command:sub(2)
    return vim.tbl_contains(skills.get_skill_slash_commands(), skill_name)
end

---@type cmp.Source
local slash_command_source = {}

function slash_command_source.new()
    return setmetatable({}, { __index = slash_command_source })
end

--- exposed for tests (the raw cmp.Source implementation)
M.source = slash_command_source

function slash_command_source:get_keyword_pattern()
    return slash_word_vim_pattern
end

---@param params cmp.CompleteParams
---@param callback fun(items: cmp.Item[])
function slash_command_source:complete(params, callback)
    -- only offer candidates once the user has typed "/" (avoids a full-list
    -- popup on every keystroke while the buffer has no slash prefix yet)
    local slash_word = params.context.cursor_before_line:match(slash_word_lua_pattern .. "$")
    if not slash_word then
        callback({})
        return
    end

    local line = params.context.cursor_before_line .. params.context.cursor_after_line
    local cursorpos = #params.context.cursor_before_line + 1
    local commands = prompt_parser.SlashCommandCompletion(slash_word, line, cursorpos)
    -- SlashCommandCompletion iterates tables with pairs() (unordered);
    -- sort so the menu is stable between keystrokes
    table.sort(commands)

    local items = {}
    for _, command in ipairs(commands) do
        local skill = is_skill_command(command)
        table.insert(items, {
            label = command,
            -- keep the leading "/" so inserting replaces the typed prefix
            word = command,
            filterText = command,
            kind = skill and CompletionItemKind.Class or CompletionItemKind.Function,
            -- explicit icon: this cmp version only falls back to lspkind's
            -- symbol_map (not installed here), so without this there are no
            -- icons. kind_text = "" hides the kind text column ("Class"/
            -- "Function"); the "skill" annotation lives in the menu column
            -- via labelDetails below.
            cmp = {
                icon = skill and icons.skill or icons.command,
                kind_text = "",
            },
            -- menu-column text (right side); NOTE: plain `detail` is not
            -- rendered by this cmp version, labelDetails.detail is what shows
            labelDetails = skill and { detail = "skill" } or nil,
        })
    end
    callback(items)
end

--- Number of candidates to skip when jumping a "half screen" with <C-D>/<C-U>.
---@return integer count
local function half_screen_count()
    return math.max(1, math.floor((vim.o.lines - vim.o.cmdheight) / 2))
end

--- Insert-mode mappings for the completion menu in AskAgentInput.
---
--- FYI cmp ships NO default insert-mode keys (`cmp.config.default()` has
--- `mapping = {}`), so without this table the menu is visible but inert: no
--- way to move through it or accept an item. These mirror the keys already in
--- use for cmp's cmdline completion in the user's config (<Tab>/<S-Tab> to
--- navigate, <C-D>/<C-U> to jump) plus the native-LSP habits (<C-y> accept,
--- <C-e> dismiss).
---
--- Deliberately NOT mapped:
---   * <CR>      -- reserved for "submit the message" (buffer-local mapping in
---                  agents/frontend.lua); that mapping is menu-aware instead
---                  (see M.accept_selected_completion)
---   * <Up>/<Down> -- cursor movement in a multi-line prompt box
---   * <C-d>/<C-u> -- delete-word / delete-to-line-start in insert mode
---@param cmp table the `cmp` module
---@return table<string, table> mappings
function M.completion_mappings(cmp)
    return {
        ["<Tab>"] = cmp.mapping.select_next_item(),
        ["<S-Tab>"] = cmp.mapping.select_prev_item(),
        -- <C-n>/<C-p> also open the menu when it is closed (fallback = whatever
        -- the key does natively, i.e. insert-mode next/previous line)
        ["<C-n>"] = cmp.mapping(function(fallback)
            if cmp.visible() then
                cmp.select_next_item()
            else
                fallback()
            end
        end),
        ["<C-p>"] = cmp.mapping(function(fallback)
            if cmp.visible() then
                cmp.select_prev_item()
            else
                fallback()
            end
        end),
        ["<C-y>"] = cmp.mapping.confirm({ select = true }),
        ["<C-e>"] = cmp.mapping.abort(),
        ["<C-D>"] = cmp.mapping.select_next_item({ count = half_screen_count() }),
        ["<C-U>"] = cmp.mapping.select_prev_item({ count = half_screen_count() }),
        ["<C-b>"] = cmp.mapping.scroll_docs(-4),
        ["<C-f>"] = cmp.mapping.scroll_docs(4),
        ["<C-Space>"] = cmp.mapping.complete(),
    }
end

--- Whether the cmp completion menu is currently open.
--- False when cmp is not installed (optional dependency).
---@return boolean is_visible
function M.is_completion_menu_visible()
    local cmp_ok, cmp = pcall(require, "cmp")
    if not cmp_ok then
        return false
    end
    return cmp.visible()
end

--- Accept the selected completion item (menu must be open).
--- Used by the menu-aware <CR> in AskAgentInput: <Tab> to move, <CR> to pick.
---@return boolean handled -- true when a completion was accepted
function M.accept_selected_completion()
    local cmp_ok, cmp = pcall(require, "cmp")
    if not cmp_ok or not cmp.visible() then
        return false
    end
    cmp.confirm({ select = true })
    return true
end

--- Close the completion menu without accepting anything.
--- Used by the menu-aware <C-c> in AskAgentInput.
---@return boolean handled -- true when a menu was dismissed
function M.dismiss_completion_menu()
    local cmp_ok, cmp = pcall(require, "cmp")
    if not cmp_ok or not cmp.visible() then
        return false
    end
    cmp.abort()
    return true
end

--- Register the cmp source and apply buffer-local cmp config to AskAgentInput.
--- Safe to call when nvim-cmp is not installed (no-op).
function M.setup()
    local ok, cmp = pcall(require, "cmp")
    if not ok then
        return
    end

    cmp.register_source(M.source_name, slash_command_source)

    -- BufWinEnter/BufEnter patterns match the buffer NAME; AskAgentInput is the
    -- buffer name set in UserInputWindow (a reused scratch buffer, so this fires
    -- on every open, not just the first).
    vim.api.nvim_create_autocmd({ "BufWinEnter", "BufEnter" }, {
        pattern = "AskAgentInput",
        callback = function()
            -- re-check: cmp is lazy-loaded in user configs, so it may only be
            -- available now (or never, if the user drops the dependency)
            local cmp_ok, cmp_mod = pcall(require, "cmp")
            if not cmp_ok then
                return
            end
            cmp_mod.setup.buffer({
                sources = {
                    { name = M.source_name },
                },
                -- FYI cmp has no default insert-mode keys, so the menu needs its
                -- own; buffer-local wins over any global cmp mapping config
                mapping = M.completion_mappings(cmp_mod),
            })
        end,
    })
end

return M
