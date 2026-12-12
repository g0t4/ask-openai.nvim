local log = require("devtools.logs.logger").universal()

local M = {}

---@param file_path string
---@return string[]
function M.read_file_lines(file_path)
    if vim.fn.filereadable(file_path) == 0 then
        log:info("read_file_lines failed to read: " .. tostring(file_path) .. " does not exist!")
        return {}
    end
    local lines = {}
    for line in io.lines(file_path) do
        table.insert(lines, line)
    end
    return lines
end

---@param file_path string
---@return string?
function M.read_text(file_path)
    file_path = vim.fn.expand(file_path)
    if vim.fn.filereadable(file_path) == 0 then
        log:info("read_text failed to read: " .. tostring(file_path) .. " does not exist!")
        return nil
    end
    local file = io.open(file_path, "r")
    local content = file:read("*a")
    file:close()
    return content
end

function M.get_file_absolute_path(bufnr)
    bufnr = bufnr or 0
    return vim.api.nvim_buf_get_name(bufnr)
end

function M.get_file_relative_path(bufnr)
    bufnr = bufnr or 0
    local absolute_path = vim.api.nvim_buf_get_name(bufnr)
    local relative_path = vim.fn.fnamemodify(absolute_path, ":.")
    return relative_path
end

function M.get_current_file_relative_path()
    -- returns full path to files outside of PWD
    return vim.fn.expand("%")
end

function M.get_current_file_absolute_path()
    return vim.fn.expand("%:p")
end

function M.exists(path)
    local stat = vim.uv.fs_stat(path)
    return stat ~= nil
end

function M.list_directories(path)
    local entries = M.list_entries(path)

    local dirs = vim.iter(entries)
        :filter(function(entry) return entry.type == "directory" end)
        :map(function(entry) return entry.name end)
        :totable()

    return dirs
end

function M.list_entries(path)
    if not vim.fn.isdirectory(path) then
        return {}
    end

    local dir = vim.uv.fs_opendir(path, nil, 100)
    if dir == nil then
        return {}
    end

    local entries = {}
    local has_more = true

    while has_more do
        -- fs_readdir returns # entries (at a time) specified in fs_opendir
        local batch_of_entries = vim.uv.fs_readdir(dir)
        -- log:info("batch", vim.inspect(batch_of_entries))
        if not batch_of_entries then
            break
        end

        for _, entry in ipairs(batch_of_entries) do
            table.insert(entries, entry)
        end

        has_more = #batch_of_entries > 0
    end

    return entries
end

--- cwd -> repo_root (string) or `false` (cwd is not / has no git repo root)
---@type table<string, string|false>
local cached_repo_root_by_cwd = {}

---@param cwd string
---@param repo_root string|false
function M._cache_repo_root(cwd, repo_root)
    cached_repo_root_by_cwd[cwd] = repo_root
    -- one-shot autocmd so `:cd` / new cwd clears stale answers (e.g. after `git init`)
    if not M._is_repo_root_cache_autocmd_set then
        M._is_repo_root_cache_autocmd_set = true
        vim.api.nvim_create_autocmd("DirChanged", {
            desc = "Clear ask-openai repo root cache when the cwd changes",
            callback = function()
                M.clear_repo_root_cache()
            end,
        })
    end
end

--- Get the CWD's repo root directory.
--- - failures are logged already
--- - consumers only need to check for repo_root == nil
---
--- FYI cached per cwd: `git rev-parse` is a blocking subprocess and completion
--- calls this on EVERY keystroke, so uncached it made the command line lag.
--- The cache is keyed by cwd (so `:cd` invalidates it) and `DirChanged` clears
--- it, which also picks up `git init` happening after the first miss.
---@return string|nil repo_root -- nil = cannot find repo_root, or this is not a git repo
function M.get_repo_root()
    local cwd = vim.fn.getcwd()
    if cached_repo_root_by_cwd[cwd] ~= nil then
        -- NB `false` is a cached "this cwd is not a git repo" answer
        return cached_repo_root_by_cwd[cwd] or nil
    end

    -- PRN also check?? git rev-parse --is-inside-work-tree 2>/dev/null  1>/dev/null
    local rev_parse = vim.fn.systemlist('git rev-parse --show-toplevel')
    if vim.v.shell_error ~= 0 then
        log:info("git rev-parse --show-toplevel failed with error", vim.inspect(vim.v.shell_error))
        M._cache_repo_root(cwd, false)
        return nil
    end
    if #rev_parse == 0 then
        log:info("git rev-parse returned empty output")
        M._cache_repo_root(cwd, false)
        return nil
    end
    local repo_root = vim.fn.trim(rev_parse[1])
    if not vim.fn.isdirectory(repo_root) then
        log:error("git rev-parse returned path that is not a directory:", vim.inspect(repo_root))
        M._cache_repo_root(cwd, false)
        return nil
    end
    M._cache_repo_root(cwd, repo_root)
    return repo_root, nil
end

--- Drop the cached repo roots (called on DirChanged; also handy in tests)
function M.clear_repo_root_cache()
    cached_repo_root_by_cwd = {}
end

return M
