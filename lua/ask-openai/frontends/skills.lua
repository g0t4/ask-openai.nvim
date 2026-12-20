local log = require("devtools.logs.logger").universal()
local files = require("ask-openai.helpers.files")

local M = {}

--- Remove a slash command from text, wherever it appears (start, end, middle, or the
--- entire text). Repeatedly applies the removal patterns until the text stabilises so
--- duplicate commands all get removed.
---
--- FYI fixed the lone-command case here (a command with no surrounding whitespace,
--- e.g. the whole prompt being "/compact"): the original patterns all required
--- whitespace adjacent to the command, so a lone command never matched and the skill
--- was never injected.
---@param text string
---@param command string -- the command to remove, e.g. "/my_skill"
---@return boolean any_removed -- whether the command was found (and removed)
---@return string cleaned_text
function M.strip_slash_command(text, command)
    local escaped_command = vim.pesc(command)
    local cleaned_text = text
    while true do
        local start_of_iteration_text = cleaned_text
        -- Remove command at the start (optional leading whitespace, mandatory
        -- trailing whitespace to separate from following text).
        cleaned_text = cleaned_text:gsub("^%s*" .. escaped_command .. "%s+", "")
        -- Remove command at the end (preceded by whitespace, optional trailing
        -- whitespace before end of string).
        cleaned_text = cleaned_text:gsub("%s+" .. escaped_command .. "%s*$", "")
        -- Remove command surrounded by whitespace on both sides, preserving a
        -- single space where the command was.
        cleaned_text = cleaned_text:gsub("(%s+)" .. escaped_command .. "%s+", "%1")
        -- Remove a command that is the entire text (no surrounding whitespace to strip).
        cleaned_text = cleaned_text:gsub("^%s*" .. escaped_command .. "%s*$", "")
        if cleaned_text == start_of_iteration_text then
            break
        end
    end
    local any_removed = cleaned_text ~= text
    if any_removed then
        log:trace("original text: `" .. text .. "`")
        log:trace("         detect: `" .. command .. "`")
        log:trace("     new text: `" .. cleaned_text .. "`")
    end
    return any_removed, cleaned_text
end

--- Replace skill slash commands in text with their skill contents.
--- Commands are stripped from the text and the skill contents are appended at the end.
--- Used for follow-up agent messages (e.g. "/compact"), mirroring prompt_parser.render's
--- skill injection for the initial prompt.
---@param text string
---@return string expanded_text
---@return table<string, boolean> matched_skill_names -- set of matched skill names (no leading "/")
function M.expand_skill_slash_commands(text)
    local skill_contents = {}
    ---@type table<string, boolean>
    local matched_skill_names = {}
    local expanded_text = text
    for _, skill_name in ipairs(M.get_skill_slash_commands()) do
        local command = "/" .. skill_name
        local is_found, remaining_text = M.strip_slash_command(expanded_text, command)
        if is_found then
            expanded_text = remaining_text
            matched_skill_names[skill_name] = true
            local skill_content = M.load_skill(skill_name)
            if skill_content then
                table.insert(skill_contents, skill_content)
            end
        end
    end
    if #skill_contents > 0 then
        local is_remainder_blank = vim.trim(expanded_text) == ""
        if is_remainder_blank then
            -- FYI no leading newline when the command was the entire text (e.g. lone "/compact")
            expanded_text = table.concat(skill_contents, "\n")
        else
            expanded_text = expanded_text .. "\n" .. table.concat(skill_contents, "\n")
        end
    end
    return expanded_text, matched_skill_names
end

-- Cache of skill name -> absolute path of the skill markdown file
M._skill_paths_by_name = {}
-- Cache of skill name -> skill md contents
M._skill_contents_by_name = {}

---@param raw string
---@return string cleaned
function M.clean_contents(raw)
    local content = raw

    -- Remove YAML front‑matter
    if content:match("^%-%-%-") then
        -- Remove everything from the opening '---' to the next closing '---' line,
        -- and consume any following whitespace (including CRLF line endings).
        content = content:gsub("^%-%-%-.-%-%-%-%s*", "")
    end

    -- strip HTML comments (non‑greedy)
    content = content:gsub("<!--.-?-->", "")

    content = vim.trim(content)
    return content
end

--- The content is cached after the first read.
---@param name string The name of the skill
---@return string|nil The skill contents after stripping HTML comments and YAML front‑matter,
---                or nil if the skill cannot be found.
function M.load_skill(name)
    if not name or name == "" then
        error("skill name is required for load_skill")
    end

    if M._skill_contents_by_name[name] then
        return M._skill_contents_by_name[name]
    end

    if not M._skill_paths_by_name[name] then
        -- Populate paths (TODO I don't like this.. rename get_skill_slash_commands or split out some functionality)
        M.get_skill_slash_commands()
    end

    local path = M._skill_paths_by_name[name]
    if not path or vim.fn.filereadable(path) == 0 then
        log:error(string.format("skill file not found: %s", name))
        return nil
    end

    local raw = files.read_text(path)
    if not raw then
        log:error(string.format("Empty skill %s in %s", name, path))
        return nil
    end

    local content = M.clean_contents(raw)
    M._skill_contents_by_name[name] = content
    return content
end

M.cached_skill_slash_commands = nil

--- Internal loader that populates `M._skill_paths_by_name` and returns the command list.
---@return string[] List of slash commands (e.g., "/my_skill")
local function _load_skill_slash_commands()
    local global_skills_dir = vim.fn.expand("~/knowledge/skills")
    local paths = {}
    if vim.fn.isdirectory(global_skills_dir) == 1 then
        -- * global skill directories
        local dir_names = files.list_directories(global_skills_dir)
        for _, name in ipairs(dir_names) do
            paths[name] = global_skills_dir .. "/" .. name .. "/SKILL.md"
        end

        -- * global standalone markdown files
        local entries = files.list_entries(global_skills_dir)
        for _, entry in ipairs(entries) do
            if entry.type == "file" and entry.name:match("%.md$") then
                local skill_name = entry.name:gsub("%.md$", "")
                if paths[skill_name] then
                    vim.notify(string.format(
                        "Skill name collision: '%s' already registered; overriding with global file %s",
                        skill_name,
                        global_skills_dir .. "/" .. entry.name
                    ), vim.log.levels.WARN)
                end
                paths[skill_name] = global_skills_dir .. "/" .. entry.name
            end
        end
    end

    -- * repo‑specific skills: <repo_root>/.knowledge/local/skills
    local repo_root = files.get_repo_root()
    if not repo_root then
        return paths
    end
    local repo_skills_dir = repo_root .. '/.knowledge/local/skills'
    if vim.fn.isdirectory(repo_skills_dir) ~= 1 then
        return paths
    end
    -- * repo-specific skill directories
    local dir_names = files.list_directories(repo_skills_dir)
        for _, name in ipairs(dir_names) do
            if paths[name] then
                vim.notify(string.format(
                    "Skill name collision: '%s' already registered; overriding with repo directory %s",
                    name,
                    repo_skills_dir .. '/' .. name
                ), vim.log.levels.WARN)
            end
            paths[name] = repo_skills_dir .. '/' .. name .. '/SKILL.md'
        end

    -- * repo-specific standalone markdown files
    local entries = files.list_entries(repo_skills_dir)
        for _, entry in ipairs(entries) do
            if entry.type == 'file' and entry.name:match('%.md$') then
                local skill_name = entry.name:gsub('%.md$', '')
                if paths[skill_name] then
                    vim.notify(string.format(
                        "Skill name collision: '%s' already registered; overriding with repo file %s",
                        skill_name,
                        repo_skills_dir .. '/' .. entry.name
                    ), vim.log.levels.WARN)
                end
                paths[skill_name] = repo_skills_dir .. '/' .. entry.name
            end
        end
    return paths
end

--- List of slash commands for skills (cached after first load)
---@return string[] List of slash commands (e.g., "/my_skill")
function M.get_skill_slash_commands()
    if M.cached_skill_slash_commands then
        return M.cached_skill_slash_commands
    end
    local paths = _load_skill_slash_commands()
    M._skill_paths_by_name = paths
    local names = vim.tbl_keys(paths)
    M.cached_skill_slash_commands = names
    return names
end

return M
