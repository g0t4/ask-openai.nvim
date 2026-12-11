local files = require("ask-openai.helpers.files")
local skills = require("ask-openai.frontends.skills")

--- Repo recaps: compressed saved threads in `<repo_root>/.agents/recaps/*.md`.
---
--- A recap is the resumable snapshot of ONE work topic (see the /recap and
--- /update_recap skills). A `/resume_<name>` slash command inlines the recap's
--- contents into a user message -- same rails as skills: the command is
--- stripped from the text, contents are appended, and the user's own
--- "here's what I want to do next" text is preserved. That lets a FRESH trace
--- resume a prior thread (mainly after /compact, or across nvim restarts)
--- without carrying the old message history.
---
--- Tab completion on `/resume_` IS the picker: list_recap_names() feeds
--- prompt_parser.SlashCommandCompletion, so `<TAB>` after `/resume_` shows
--- every recap in the repo. No separate picker UI needed.
---
--- One repo = one recaps directory: `.agents/recaps` (skills live in
--- `.agents/local/skills`; recaps deliberately have their own single spot --
--- other summary-ish directories are being consolidated into it).

local M = {}

M.RECAPS_DIR_RELATIVE = ".agents/recaps"
M.RESUME_PREFIX = "/resume_"

--- The repo's recaps directory (absolute), or nil when unavailable
--- (not in a git repo, or no `.agents/recaps` yet).
---@return string|nil dir
function M.get_recaps_dir()
    local repo_root = files.get_repo_root()
    if not repo_root then
        return nil
    end
    local recaps_dir = repo_root .. "/" .. M.RECAPS_DIR_RELATIVE
    local is_directory = vim.fn.isdirectory(recaps_dir) == 1
    return is_directory and recaps_dir or nil
end

--- Recap names = markdown file stems (".md" dropped), sorted.
--- NOT cached: directory listings are trivial and completion/expansion should
--- see freshly created/renamed recap files immediately.
---@return string[] names
function M.list_recap_names()
    local recaps_dir = M.get_recaps_dir()
    if not recaps_dir then
        return {}
    end
    local names = {}
    for _, entry in ipairs(files.list_entries(recaps_dir)) do
        local is_markdown_file = entry.type == "file" and entry.name:match("%.md$") ~= nil
        if is_markdown_file then
            -- FYI assign first: gsub returns (string, count) and a direct
            -- call as the last arg would expand BOTH into table.insert
            local name_without_extension = entry.name:gsub("%.md$", "")
            table.insert(names, name_without_extension)
        end
    end
    table.sort(names)
    return names
end

---@param name string
---@return string|nil contents -- trimmed recap body, nil when unreadable
local function read_recap_contents(name)
    local recaps_dir = M.get_recaps_dir()
    if not recaps_dir then
        return nil
    end
    local path = recaps_dir .. "/" .. name .. ".md"
    local raw = files.read_text(path)
    if not raw then
        return nil
    end
    return vim.trim(raw)
end

--- Expand `/resume_<name>` commands by inlining recap contents.
---
--- The command is stripped from the text (via the skills stripper, which is
--- boundary-safe: it only matches commands delimited by whitespace/string
--- edges, so "/resume_alpha" never matches inside "/resume_alpha-beta") and
--- the contents are appended -- same shape as skills.expand_skill_slash_commands.
--- Each inlined recap is prefixed with a header carrying its repo-relative
--- path, so the agent knows where the recap lives (e.g. for /update_recap
--- later).
---
--- Unknown or bare ("/resume_" with no name) commands raise an error listing
--- the available recaps -- better a loud failure than command text leaking
--- into the model's message.
---
---@param text string
---@return string expanded_text
---@return table<string, boolean> matched_resume_names -- set of matched recap names
function M.expand_resume_slash_commands(text)
    local contains_resume_command = text:find(vim.pesc(M.RESUME_PREFIX), 1, true) ~= nil
    if not contains_resume_command then
        return text, {}
    end

    local available_names = M.list_recap_names()
    local known_names_by_name = {}
    for _, name in ipairs(available_names) do
        known_names_by_name[name] = true
    end

    -- Capture the maximal name run after /resume_ so a stem that is a prefix
    -- of another ("/resume_alpha" vs "/resume_alpha-beta") can never
    -- cross-match. Trailing dots are trimmed so "/resume_alpha." in prose
    -- still matches the "alpha" recap.
    local matched_resume_names = {}
    local unknown_recap_names = {}
    for captured_name in text:gmatch(M.RESUME_PREFIX .. "([%w%-_%.]+)") do
        local name_without_trailing_dots = captured_name:gsub("%.+$", "")
        if known_names_by_name[name_without_trailing_dots] then
            matched_resume_names[name_without_trailing_dots] = true
        else
            table.insert(unknown_recap_names, captured_name)
        end
    end

    -- Bare "/resume_" (no name chars, or nothing but whitespace after it):
    local has_bare_resume_command = text:find(vim.pesc(M.RESUME_PREFIX) .. "[^%w%-_%.]") ~= nil
        or text:match(vim.pesc(M.RESUME_PREFIX) .. "%s*$") ~= nil
    local has_unmatched_resume_command = #unknown_recap_names > 0 or has_bare_resume_command
    if has_unmatched_resume_command then
        local available_display = (#available_names > 0)
            and table.concat(available_names, ", ")
            or "(none found in " .. M.RECAPS_DIR_RELATIVE .. ")"
        local problem_display = (#unknown_recap_names > 0)
            and ("no recap named '" .. table.concat(unknown_recap_names, "', '") .. "'")
            or "'/resume_' needs a recap name"
        error("AskAgent: " .. problem_display .. ". Available: " .. available_display)
    end

    local recap_contents = {}
    for _, name in ipairs(available_names) do -- sorted => deterministic inline order
        if matched_resume_names[name] then
            local contents = read_recap_contents(name)
            if not contents then
                error("AskAgent: recap file unreadable: " .. M.RECAPS_DIR_RELATIVE .. "/" .. name .. ".md")
            end
            -- Header carries the repo-relative path so the agent knows where
            -- the recap lives from the get-go.
            local header = "[Resumed thread - recap: " .. M.RECAPS_DIR_RELATIVE .. "/" .. name .. ".md]"
            table.insert(recap_contents, header .. "\n" .. contents)
        end
    end

    -- Strip the commands from the text, then append contents (skills-style:
    -- no leading newline when the command was the entire message).
    local expanded_text = text
    for _, name in ipairs(available_names) do
        if matched_resume_names[name] then
            local _, stripped_text = skills.strip_slash_command(expanded_text, M.RESUME_PREFIX .. name)
            expanded_text = stripped_text
        end
    end

    local is_remainder_blank = vim.trim(expanded_text) == ""
    if #recap_contents > 0 then
        local joined_contents = table.concat(recap_contents, "\n")
        if is_remainder_blank then
            expanded_text = joined_contents
        else
            expanded_text = expanded_text .. "\n" .. joined_contents
        end
    end

    return expanded_text, matched_resume_names
end

return M
