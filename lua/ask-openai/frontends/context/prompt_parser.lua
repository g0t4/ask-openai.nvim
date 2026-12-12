local log = require("devtools.logs.logger").universal()
local skills = require("ask-openai.frontends.skills")
local recaps = require("ask-openai.frontends.recaps")
local local_share = require("ask-openai.config.local_share")
local models = require("ask-openai.config.models")

local M = {}

---@class ParsedIncludes
---@field yanks boolean
---@field current_file boolean
---@field ctags? boolean
---@field matching_ctags? boolean
---@field norag? boolean
---@field project? boolean
---@field rendered_prompt string
---@field use_tools? boolean
---@field apply_template_only? boolean
---@field include_selection? boolean
---@field reasoning_low? boolean
---@field reasoning_medium? boolean
---@field reasoning_high? boolean
---@field reasoning_off? boolean
---@field not_course? boolean
---@field COURSE_PROMPT? string
local Includes = {}
Includes.__index = Includes
Includes.COURSE_PROMPT = "demo5"
-- Includes.COURSE_PROMPT = nil
M.Includes = Includes

---@return ParsedIncludes
function Includes.new(initial)
    local self = {
        yanks = initial.yanks or false,
        current_file = initial.current_file or false,
        ctags = initial.ctags,
        matching_ctags = initial.matching_ctags,
        norag = initial.norag or false,
        project = initial.project or false,
        rendered_prompt = initial.rendered_prompt or "",
        use_tools = initial.use_tools or false,
        apply_template_only = initial.apply_template_only or false,
        include_selection = initial.include_selection or false,
        reasoning_low = initial.reasoning_low or false,
        reasoning_medium = initial.reasoning_medium or false,
        reasoning_high = initial.reasoning_high or false,
        reasoning_off = initial.reasoning_off or false,
        not_course = initial.not_course or true, -- true effectively disables this setting while not removing it... so I can flip it back on for future courses
    }
    setmetatable(self, Includes)
    return self
end

---@param self ParsedIncludes
---@return "low"|"medium"|"high"|"off"|nil
function Includes.get_reasoning_level(self)
    -- TODO as needed, map this to other model reasoning effort/level values... if they differ from low/medium/high/off
    if self.reasoning_low then
        return models.GPTOSS_REASONING_EFFORT.LOW
    elseif self.reasoning_medium then
        return models.GPTOSS_REASONING_EFFORT.MEDIUM
    elseif self.reasoning_high then
        return models.GPTOSS_REASONING_EFFORT.HIGH
    elseif self.reasoning_off then
        return models.GPTOSS_REASONING_EFFORT.OFF
    else
        return nil
    end
end

-- expose the slash commands list publicly for reuse elsewhere
M.slash_commands = {
    YANKS            = "/yanks",
    FILE             = "/file",
    TOOLS            = "/tools",
    SELECTION        = "/selection",
    TEMPLATE_ONLY    = "/WIP_template",
    NORAG            = "/norag",

    -- coordinator mode (primary agent only, no tool calls beyond subagent)
    COORDINATOR      = "/coordinator",

    -- reasoning levels
    REASONING_LOW    = "/low",
    REASONING_MEDIUM = "/medium",
    REASONING_HIGH   = "/high",
    REASONING_OFF    = "/off",

    NOT_COURSE = "/not_course",
}

--- Registration table for slash commands that perform text replacements.
--- Maps command string (e.g., "/cwd") to a function returning the replacement text.
M._replacement_slash_commands = {}

--- Register a slash command that replaces itself with a computed string.
--- The function is only called if the command is found in the prompt.
---@param command string The slash command (e.g., "/cwd")
---@param replacer fun(): string Function returning the replacement text
function M.register_replacement_command(command, replacer)
    M._replacement_slash_commands[command] = replacer
end

-- Register built-in replacement commands
M.register_replacement_command("/cwd", function()
    return vim.fn.getcwd()
end)

M.register_replacement_command("/dotfiles", function()
    return vim.fn.expand("~/repos/github/g0t4/dotfiles")
end)

M.register_replacement_command("/ask-openai.nvim", function()
    return vim.fn.expand("~/repos/github/g0t4/ask-openai.nvim")
end)

--- Whether to scan `.agents/recaps` and offer the repo's `/resume_<name>` list.
--- Only once the lead has typed ALL of "/resume_" -- i.e. the user picked the
--- hint (or typed the prefix) and is now choosing WHICH recap to resume.
--- Everything shorter ("/", "/r", "/res", "") skips the scan: completion runs
--- on EVERY keystroke and the scan is not free (it resolves the repo root and
--- reads a directory).
---@param lead string
---@return boolean should_list_recap_names
local function lists_recap_names_for_lead(lead)
    return lead:sub(1, #recaps.RESUME_PREFIX) == recaps.RESUME_PREFIX
end

--- Completion function for slash commands used by user commands.
-- Returns a list of completions matching the lead entered.
--
-- Recap resuming works as a two-step picker via plain <TAB>:
--   1. a top-level `/` (or `/r`, `/res`, ...) offers the bare `/resume_` HINT, so
--      resuming is discoverable even if you forget the prefix exists
--   2. accepting that hint and tabbing again lists the repo's recap NAMES
--      (`/resume_<name>`), which is the picker itself
-- FYI the hint is a constant (free) while the name list scans `.agents/recaps`
-- (expensive), so names are only listed for a full "/resume_" lead -- see
-- lists_recap_names_for_lead above.
---@param arglead string The current argument lead typed by the user.
---@param cmdline string The full command line.
---@param cursorpos number The cursor position.
---@return string[] List of matching completions.
function M.SlashCommandCompletion(arglead, cmdline, cursorpos)
    local result = {}
    local escaped = vim.pesc(arglead)
    local should_list_recap_names = lists_recap_names_for_lead(arglead)

    -- * static slash commands
    for _, cmd in pairs(M.slash_commands) do
        if cmd:find('^' .. escaped) then
            table.insert(result, cmd)
        end
    end

    -- * replacement slash commands
    for cmd in pairs(M._replacement_slash_commands) do
        if cmd:find('^' .. escaped) then
            table.insert(result, cmd)
        end
    end

    -- * add skill prompts
    -- FYI first load will happen on first completion, s/b fine for slight delay
    for _, cmd in ipairs(skills.get_skill_slash_commands()) do
        cmd = "/" .. cmd
        if cmd:find('^' .. escaped) then
            table.insert(result, cmd)
        end
    end

    -- * add the bare /resume_ hint (a constant, no directory scan) so resuming
    --   is discoverable wherever the hint still matches the lead -- same filter
    --   as every other command, so "/resume_alpha" doesn't offer it back
    if recaps.RESUME_PREFIX:find('^' .. escaped) then
        table.insert(result, recaps.RESUME_PREFIX)
    end

    -- * add recap resume commands (/resume_<name>, repo .agents/recaps) --
    --   tab completion IS the recap picker (no separate picker UI)
    --   only for a full "/resume_" lead (see function docs above)
    if should_list_recap_names then
        for _, recap_name in ipairs(recaps.list_recap_names()) do
            local cmd = recaps.RESUME_PREFIX .. recap_name
            if cmd:find('^' .. escaped) then
                table.insert(result, cmd)
            end
        end
    end
    return result
end

--- Applies all registered replacement slash commands to the prompt.
---@param prompt string
---@return string modified_prompt
local function apply_replacement_slash_commands(prompt)
    local modified_prompt = prompt

    for command, replacer in pairs(M._replacement_slash_commands) do
        -- Only compute replacement if command is actually in the prompt
        if modified_prompt:find(vim.pesc(command)) then
            local replacement = replacer()
            local max_iterations = 10
            local iteration = 0
            while iteration < max_iterations do
                local changed = false

                -- Start of prompt
                local new_prompt, count = modified_prompt:gsub("^%s*" .. vim.pesc(command) .. "(%s+)", function(match_after)
                    return replacement .. match_after
                end)
                if count > 0 then modified_prompt = new_prompt; changed = true end

                -- End of prompt
                new_prompt, count = modified_prompt:gsub("(%s+)" .. vim.pesc(command) .. "%s*$", function(match_before)
                    return match_before .. replacement
                end)
                if count > 0 then modified_prompt = new_prompt; changed = true end

                -- Middle of prompt
                new_prompt, count = modified_prompt:gsub("(%s+)" .. vim.pesc(command) .. "(%s+)", function(match_before, match_after)
                    return match_before .. replacement .. match_after
                end)
                if count > 0 then modified_prompt = new_prompt; changed = true end

                if not changed then break end
                iteration = iteration + 1
            end
        end
    end

    return modified_prompt
end

---@param prompt? string
---@return ParsedIncludes
function M.render(prompt)
    prompt = prompt or ""

    -- * inject skills first
    local rendered_prompt = skills.expand_skill_slash_commands(prompt)

    -- * inline /resume_<recap> commands (repo .agents/recaps) -- same rails as
    --   skills: command stripped, recap contents appended, user text preserved
    rendered_prompt = recaps.expand_resume_slash_commands(rendered_prompt)

    -- * apply replacement slash commands (e.g., /cwd)
    rendered_prompt = apply_replacement_slash_commands(rendered_prompt)

    ---@type table<string, string>
    M.slash_command_to_field = {
        [M.slash_commands.YANKS] = "yanks",
        [M.slash_commands.FILE] = "current_file",
        [M.slash_commands.TOOLS] = "use_tools",
        [M.slash_commands.TEMPLATE_ONLY] = "apply_template_only",
        [M.slash_commands.SELECTION] = "include_selection",
        [M.slash_commands.NORAG] = "norag",

        -- reasoning levels
        [M.slash_commands.REASONING_LOW] = "reasoning_low",
        [M.slash_commands.REASONING_MEDIUM] = "reasoning_medium",
        [M.slash_commands.REASONING_HIGH] = "reasoning_high",
        [M.slash_commands.REASONING_OFF] = "reasoning_off",
        [M.slash_commands.COORDINATOR] = "coordinator",
        [M.slash_commands.NOT_COURSE] = "not_course",
    }

    local includes = Includes.new({})
    -- * detect static commands
    for _, command in pairs(M.slash_commands) do
        local found
        found, rendered_prompt = skills.strip_slash_command(rendered_prompt, command)
        local field = M.slash_command_to_field[command]
        -- log:info("field", field)
        if field then
            -- only set if slash command was found
            -- otherwise defer to Includes.new ctor for defaults
            if found == true then
                -- log:info("  found", found)
                includes[field] = found
            end
        else
            local msg = "missing field for slash command: " .. command
            vim.notify(msg, vim.log.levels.ERROR)
            log:error(msg)
        end
    end
    includes.rendered_prompt = rendered_prompt
    -- log:trace("includes", vim.inspect(includes))
    return includes
end

return M
