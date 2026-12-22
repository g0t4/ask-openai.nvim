-- telescope deps:
local actions = require('telescope.actions')
local finders = require('telescope.finders')
local pickers = require('telescope.pickers')
local entry_display = require "telescope.pickers.entry_display"
local utils = require('telescope.utils') -- to use as a dependency, see https://github.com/nvim-telescope/telescope.nvim/blob/271832a170502dbd92b29fc67755098d8b09838a/lua/telescope/utils.lua#L235
local sorters = require('telescope.sorters')
local previewers = require('telescope.previewers')
local state = require('telescope.actions.state')
-- non-telescope deps:
local files = require("ask-openai.helpers.files")
local log = require('devtools.logs.logger').universal()
local AsyncDynamicFinder = require('telescope._extensions.ask_semantic_grep.async_dynamic_finder')
local HLGroups = require('ask-openai.hlgroups')
local client = require('ask-openai.rag.client.client')

local parse_directives = require('telescope._extensions.ask_semantic_grep.directives')
local latest_query_num = 0
local model_ns = vim.api.nvim_create_namespace("ask_semantic_grep_model")
local models = {
    qwen = { label = "Qwen", hl = "AskGrepQwen", color = "#c4a7ff" },
    jina = { label = "Jina", hl = "AskGrepJina", color = "#60e5cb" },
}

local last_rag_request_id, last_rag_cancel_request

---@param semantic_grep_request LSPSemanticGrepRequest
---@param lsp_buffer_number integer
---@param process_result fun(entry: SemanticGrepTelescopeEntryMatch)
---@param process_complete fun()
---@param entry_maker fun(match: LSPRankedMatch): SemanticGrepTelescopeEntryMatch
function _semantic_grep(semantic_grep_request, lsp_buffer_number, process_result, process_complete, entry_maker)
    if last_rag_cancel_request then
        log:info("canceling semantic_grep request, last_client_request_id: " .. vim.inspect(last_rag_request_id))
        last_rag_cancel_request()
        last_rag_cancel_request = nil
    end

    local _rag_request_id, _rag_cancel_request
    _rag_request_id, _rag_cancel_request = client.semantic_grep_with_timeout(semantic_grep_request, lsp_buffer_number,

        ---@param rag_response SemanticGrepWithTimeoutResponseObj -- FYI I call this obj in several spots, stick with it or rename all of them
        function(rag_response)
            -- Ensure this is the most recent request before processing results.
            if last_rag_request_id ~= _rag_request_id then
                return
            end

            -- No longer need a cancel handler after the response.
            last_rag_cancel_request = nil

            if rag_response.result and rag_response.result.isError then
                log:error("semantic_grep failed: " .. (rag_response.result.error or "unknown"))
                vim.notify("semantic_grep failed: " .. (rag_response.result.error or "unknown"))
                return
            end

            local matches = (rag_response.result and rag_response.result.rag_matches) or {}
            for _, match in ipairs(matches) do
                local entry = entry_maker(match)
                process_result(entry)
            end
            process_complete()
        end, "telescope")
    last_rag_cancel_request = _rag_cancel_request
    last_rag_request_id = _rag_request_id
end

local ns = vim.api.nvim_create_namespace("rag_preview")

-- Helper to add a static footer line at the bottom of the preview buffer.
-- It inserts a new line (if needed) and highlights it to blend with the UI.
---@param bufnr integer Buffer handle
---@param text string Text to display in the footer
local function add_footer(bufnr, text)
    -- Ensure there is a blank line at the end of the buffer before adding the footer.
    local line_count = vim.api.nvim_buf_line_count(bufnr)
    -- If the last line already contains something, append a new empty line.
    if line_count == 0 or vim.api.nvim_buf_get_lines(bufnr, line_count - 1, line_count, false)[1] ~= "" then
        vim.api.nvim_buf_set_lines(bufnr, line_count, line_count, false, { "" })
        line_count = line_count + 1
    end
    -- Replace the (now empty) last line with the footer text.
    vim.api.nvim_buf_set_lines(bufnr, line_count - 1, line_count, false, { text })
    -- Highlight the whole footer line using the same border highlight as Telescope.
    vim.api.nvim_buf_add_highlight(bufnr, ns, "TelescopeResultsBorder", line_count - 1, 0, -1)
end

local preview_content_type = 0
local function is_file_preview()
    return preview_content_type == 0
end
local function is_entry_debug_preview()
    return preview_content_type == 1
end
local function is_chunk_text_preview()
    return preview_content_type == 2
end
local function reverse_cycle_preview_content()
    preview_content_type = (preview_content_type - 1) % 3
end
local function cycle_preview_content()
    preview_content_type = (preview_content_type + 1) % 3
end

local custom_buffer_previewer = previewers.new_buffer_previewer({

    title = "Semantic Grep", -- static title when no entry selected
    dyn_title = function(_, entry)
        if entry then
            local path = vim.fn.fnamemodify(entry.filename, ":~:.") -- . == relative to CWD => fallback to ~ for relative to home dir
            if entry.lnum then
                return path .. ":" .. entry.lnum
            end
            return path
        end
        return "Semantic Grep - No matches" -- unsure this ever happens, I think static is used when no results
    end,

    ---@param entry SemanticGrepTelescopeEntryMatch
    define_preview = function(self, entry)
        local filename = entry.filename
        local winid = self.state.winid
        local bufnr = self.state.bufnr

        local start_col0 = entry.match.start_column_base0 or 0 -- assume 0 if not set (i.e. uncovered_code chunk type) - reasonable for human display purposes (i.e. highlighting)
        if is_file_preview() then
            -- might not match RAG chunk text
            -- so far, I haven't noticed this, but it might not be obvious beyond a bad match or not quite right match!
            local file_path = vim.fn.expand(filename)
            local content = {}
            if vim.fn.filereadable(file_path) == 1 then
                content = vim.fn.readfile(file_path)
            else
                local error_message = {
                    "File not found " .. tostring(file_path)
                    .. "... cannot preview in telescope semantic_grep picker"
                }
                -- TODO would be neat to have a tool that tries to explain what is amiss... i.e. go to each parent until find dir that exist and explain where in the path things might've gone wrong
                --    IOTW green color text for existing dirs and then when hit dirs/file that is missing then red color text?
                log:error(error_message)
                content = error_message
            end
            vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, content)
        elseif is_entry_debug_preview() then
            vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, vim.split(vim.inspect(entry), "\n"))
        elseif is_chunk_text_preview() then
            -- useful to compare if there is a discrepancy vs file on-disk
            -- also a bit easier way to visualize full chunk text, especially if I add non-contiguous nodes in one chunk
            local chunk = entry.match.text
            if start_col0 > 0 then
                -- TODO what about byte vs char offsets? try indexing a chunk w/ emoji and see what happens with highlight
                local visible_ws = "·"
                chunk = string.rep(visible_ws, start_col0) .. chunk
            end
            vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, vim.split(chunk, "\n"))
        else
            vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "FAIL SAUCE" })
        end

        -- * non-contiguous nodes w/in a chunk
        -- - one RAG chunk has nodes that are not neighbors lexically, but are neighbors semantically
        --   i.e. python module's top-level statements => basically akin to a "module global function"
        -- - could do actual file too and have multiple regions selected, with arrow/keymap to jump up/down (perhaps Ctrl-j/k) between nodes
        --   can use mouse to move file window to scroll buffer and see diff parts, so completely reasonable to add multi selection

        ---@type string|nil
        local ft = "lua"
        vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
        local start_line_base0 = entry.match.start_line_base0
        local end_line_base0 = entry.match.end_line_base0

        if is_file_preview() then
            -- TODO! wait isn't getpos 1-based?? and if so, shouldn't this be 1-based?
            --   IIUC vim.hl.range uses getpos type inputs
            --   or like extmarks which IIRC are all 0-based?
            --   or is it a mix of 0/1? like nvim_win_get_cursor?
            --
            --   these supposed 0 based numbers are producing the right selections
            --      TODO verify the numbers I capture from treesitter (and line range) are correctly 0/1-based and mapped appropriately
            --
            local start_base0 = { start_line_base0, start_col0 } -- FYI assume 0 if start_col0 was None (set above)... presently only for uncovered_code chunks
            local end_col0 = entry.match.end_column_base0 or
                -1 -- -1 matches last line entirely (reasonable assumption for highlighting code in current file, which can be mismatched for many other reasons too)
            local finish_base0 = { end_line_base0, end_col0 }
            vim.hl.range(bufnr, ns, HLGroups.RAG_HIGHLIGHT_LINES, start_base0, finish_base0, {})
            -- TODO for column offsets => does vim.hl.range take char or byte based?
            --    what am I tracking in my chunker?
            --    TODO how to convert? vim.str_byteindex()/vim.str_utfindex()
            --    IIGC I am mostly fine, except when I use emoji... most of my code is just ASCII chars

            ft = vim.filetype.match({ filename = filename })
        elseif is_entry_debug_preview() then
            ft = "lua"
        elseif is_chunk_text_preview() then
            -- FYI no selection b/c it's just the chunk text!
            ft = vim.filetype.match({ filename = filename })
        end

        if not ft then
            -- ! DO NOT WASTE MORE TIME ON vim.filetype.match, it's a cluster fuck
            -- JUST MAP W/E does not fit for now, it doesn't matter... you're not the first person to have this issue with vim.filetype.match so just ignore it
            -- DO NOT RELY ON vim.filetype... even though the docs suggest it has no qualifications it apparently doesn't handle any of the legacy vimscript ftplugin logic? filetype.vim? (IIUC)
            if filename:match("%.ts$") then
                ft = "typescript"
            else
                log:info("filetype match failed, please manually add the mapping for the file extension (ft=" .. tostring(ft) .. ") for filename: " .. filename)
                ft = ""
            end
        end

        vim.bo[bufnr].filetype = ft
        vim.bo[bufnr].syntax = "" -- only TS
        -- require('telescope.previewers.utils').highlighter(bufnr, ft)

        -- tracking # is just to help race condition around moving cursor (in my own code, not in telescope's code which can also blow up on a race)
        latest_query_num = latest_query_num + 1
        local gen = latest_query_num
        vim.schedule(function()
            if gen ~= latest_query_num then
                return
            end
            if not vim.api.nvim_win_is_valid(winid) then
                return
            end
            if not vim.api.nvim_buf_is_loaded(bufnr) then
                return
            end

            -- * delayed window setup
            vim.api.nvim_set_option_value("number", true, { win = winid })
            vim.api.nvim_set_option_value("relativenumber", false, { win = winid })

            function scroll_to_first_highlight()
                if not is_file_preview() then
                    -- PRN during a change of preview type, would I need to scroll to top for non-file previews?
                    return
                end

                -- cursor line is 1-based, our offsets are 0-based
                local start_line_base1 = start_line_base0 + 1
                pcall(vim.api.nvim_win_set_cursor, winid, { start_line_base1, 0 })

                local window_height = vim.api.nvim_win_get_height(winid)
                local num_highlight_lines = end_line_base0 - start_line_base0
                if num_highlight_lines <= window_height then
                    -- * center it
                    vim.cmd('normal! zz')
                else
                    -- * doesn't all fit, so start on top line
                    vim.cmd('normal! zt')
                end
            end

            vim.api.nvim_win_call(winid, scroll_to_first_highlight)
        end)

        -- ---------------------------------------------------------------------
        -- Footer: display which preview mode is active (file, debug, or chunk).
        -- This appears just above the bottom border of the preview window.
        local mode_label = is_file_preview() and "FILE" or
            is_entry_debug_preview() and "DEBUG" or
            is_chunk_text_preview() and "CHUNK" or "UNKNOWN"
        add_footer(bufnr, "[ " .. mode_label .. " ]")
        -- ---------------------------------------------------------------------
    end,
})

local sort_by_score = sorters.Sorter:new {
    -- core Sorter logic: ~/.local/share/nvim/lazy/telescope.nvim/lua/telescope/sorters.lua:122-160

    ---@param entry SemanticGrepTelescopeEntryMatch
    scoring_function = function(_self, prompt, ordinal, entry, cb_add, cb_filter)
        -- 0 <= score <= 1
        return entry.match.rerank_rank
    end,

    highlighter = function(_, prompt, display)
        fzy = require "telescope.algos.fzy"
        return fzy.positions(prompt, display)
    end,
}
local Path = require "plenary.path"
cwd = vim.loop.cwd()
local path_abs = function(path)
    return Path:new(path):make_relative(cwd)
end

---@param chunk_type ChunkType
---@return string icon, string hlgroup
local get_icon_for_chunk_type = function(chunk_type)
    if chunk_type == "ts" then
        return "󱘎", HLGroups.RAG_CHUNK_TYPE_ICON_TREESITTER
    elseif chunk_type == "lines" then
        return "", HLGroups.RAG_CHUNK_TYPE_ICON_LINE_RANGE
    elseif chunk_type == "uncovered" then
        return "󱎘", HLGroups.RAG_CHUNK_TYPE_ICON_UNCOVERED_CODE
    end
end

function semantic_grep_current_filetype_picker(opts)
    -- * this runs before picker opens, so you can gather context, i.e. current filetype, its LSP, etc
    ---@type LSPSemanticGrepRequest
    local semantic_grep_request = {
        -- instruct => let server set the Instruct for semantic_grep (would be "Semantic grep of relevant code ...")
        query = "",
        vimFiletype = vim.o.filetype,
        currentFileAbsolutePath = files.get_current_file_absolute_path(),
        topK = 50,
        skipSameFile = false,
        -- PRN other file types?
    }
    -- FYI! right now domains is for GLOBAL/EVERYTHING only
    semantic_grep_request.domains = opts.domains

    local lsp_buffer_number = vim.api.nvim_get_current_buf()

    local displayer = entry_display.create {
        -- `:h telescope.pickers.entry_display`
        separator = " ",
        items = {
            { width = 5 },
            { width = 5 },
            { width = 5 },
            { width = 5 },
            { width = 1 },
            { width = 60 },
            { width = 1 },
            { width = 40 },
        },
    }

    ---@param entry SemanticGrepTelescopeEntryMatch
    local function make_display(entry)
        -- FYI hl groups
        -- ~/.local/share/nvim/lazy/telescope.nvim/plugin/telescope.lua:11-92 i.e. TelescopeResultsIdentifier

        local embed_score_percent = string.format("%.1f%%", entry.match.embed_score * 100)
        local rerank_score_percent = string.format("%.1f%%", entry.match.rerank_score * 100)
        -- use percent_str where needed, e.g. in the display text
        local icon, icon_hlgroup = utils.get_devicons(entry.filename, false)
        local coordinates = ":"
        local match = entry.match
        if match.start_line_base0 then
            -- show base1 for humans
            local start_line_base1 = match.start_line_base0 + 1
            coordinates = string.format(":%s", start_line_base1)
            -- FYI using :# means I can control+click in iterm to open the result in a new window
        end
        local path_display = path_abs(entry.filename)
        -- TODO use ratio of window width to figure out limits?
        if #path_display > 60 then
            -- path_display = utils.path_smart(entry.filename)
            path_display = "..." .. path_display:sub(-55)
        end

        local line = path_display .. coordinates -- .. " " .. entry.match.text

        local contents = ""
        if match.signature and match.signature ~= "" then
            contents = entry.match.signature
        else
            contents = entry.match.text:sub(1, 30)
        end
        -- replace newlines with backslash n => \n shows
        contents = string.gsub(contents, "\n", "\\n") --  else telescope replaces new line with a | which then screws up icon color

        local chunk_type, chunk_type_hlgroup = get_icon_for_chunk_type(entry.match.type)

        return displayer {
            { rerank_score_percent, "TelescopeResultsNumber" },
            { match.rerank_rank,    "TelescopeResultsNumber" },
            { embed_score_percent,  "TelescopeResultsNumber" },
            { match.embed_rank,     "TelescopeResultsNumber" },
            { icon,                 icon_hlgroup },
            { line },
            { chunk_type,           chunk_type_hlgroup },
            { contents,             "TelescopeResultsLine" },
        }
    end

    opts_previewer = {}
    local prompt_title = 'semantic grep 󰕡 ' .. tostring(vim.o.filetype)
    if opts.domains == "GLOBAL" then
        prompt_title = 'semantic grep 󰕡 GLOBAL domains'
    end
    if opts.domains == "EVERYTHING" then
        prompt_title = 'semantic grep 󰕡 EVERYTHING'
    end

    local function set_prompt_highlights()
        -- PRN set this always? it will apply to everything once this is called... can I have it apply just to my picker?
        apple_pink = "#ff375f"
        prefix = "#ffffff"
        -- nil, "#ffffff", , )
        bg = bg or "#181b20" -- default bg
        vim.api.nvim_set_hl(0, "TelescopePromptNormal", { fg = apple_pink, bg = bg })
        vim.api.nvim_set_hl(0, "TelescopePromptBorder", { fg = apple_pink, bg = bg })
        vim.api.nvim_set_hl(0, "TelescopePromptPrefix", { fg = prefix, bg = bg })
    end

    local pinned = opts.reranker
    -- Overlay the fixed-width prompt gutter so changing models never edits
    -- query text, moves the cursor, or starts a second search.
    local function show_model(buf, name)
        local model = models[name]
        vim.api.nvim_buf_set_extmark(buf, model_ns, 0, 0, {
            id = 1, virt_text = { { '󰕡 ' .. model.label, model.hl } },
            virt_text_pos = 'overlay', priority = 200, right_gravity = false,
        })
    end
    for _, model in pairs(models) do
        vim.api.nvim_set_hl(0, model.hl, { default = true, fg = model.color, bold = true })
    end
    local hint = pinned and "  /test includes tests" or "  /jina  /qwen  /test includes tests"
    set_prompt_highlights()
    local picker
    picker = pickers:new({
        prompt_title = prompt_title .. hint,
        prompt_prefix = '󰕡      ',
        sorting_strategy = 'ascending', -- default descending doesn't work right now due to bug with setting cursor position in results window
        -- Use a vertical layout to split results and preview top/bottom instead of left/right.
        layout_strategy = "vertical",
        layout_config = {
            preview_height = 0.8, -- ratio of total height
            prompt_position = "top",
        },

        finder = AsyncDynamicFinder:new({
            ---@param prompt string
            ---@param process_result fun(entry: SemanticGrepTelescopeEntryMatch)
            ---@param process_complete fun()
            ---@param entry_maker fun(match: LSPRankedMatch): SemanticGrepTelescopeEntryMatch
            fn = function(prompt, process_result, process_complete, entry_maker)
                local query, reranker, exclude_tests = parse_directives(prompt)
                reranker = pinned or reranker
                show_model(picker.prompt_bufnr, reranker)
                if not query:find("%S") then
                    if last_rag_cancel_request then
                        last_rag_cancel_request()
                        last_rag_cancel_request = nil
                        last_rag_request_id = nil
                    end
                    -- this is necessary to clear the list, i.e. when you clear the prompt
                    process_complete()
                    return
                end
                -- function is called each time the user changes the prompt (text in the Telescope Picker)
                -- FYI old instruct:
                --   semantic_grep_request.instruct = "Semantic grep of relevant code for display in neovim, using semantic_grep extension to telescope"
                --   * issue I hadn't noticed, in ask-openai.nvim repo, I'm always getting matches for semantic_grep related code!
                --   - `semantic grep` in the instruct became part of query
                --     - obviously not all repos
                --   - no doubt this explains some frustration I've had w/ picker results
                --   TLDR be careful with instruct, that it doesn't become the query (too)
                --     should be **generic**
                --     if terminology overlaps, just be aware it will matching on overlapping terms even when the user query isn't related
                --     IOTW don't use "semantic_grep" wording in instruct!
                semantic_grep_request.instruct = "Find code related to the user's query"
                -- TODO setup evals, i.e. auto-edit repo query="transcription ends on an edit boundary" should match:
                --   ~/repos/github/g0t4/auto-edit-suggests/auto_edit/fcpxml/builder.py:165-178
                --   perhaps copy branches into an evals repo OR just freeze a branch
                --
                local request = vim.tbl_extend("force", semantic_grep_request, {
                    query = query, reranker = reranker, excludeTests = exclude_tests,
                })
                return _semantic_grep(request, lsp_buffer_number, process_result, process_complete, entry_maker)
            end,

            ---@param match LSPRankedMatch
            ---@return SemanticGrepTelescopeEntryMatch
            entry_maker = function(match)
                ---@class SemanticGrepTelescopeEntryMatch
                ---@field match LSPRankedMatch
                ---@field value LSPRankedMatch
                ---@field display function|string -- use to create display text for picker
                ---@field filename string
                ---@field ordinal string -- for filtering? how so?
                local entry = {
                    -- required:
                    display = make_display, -- required, string|function
                    ordinal = match.text, -- required, for filtering? how so?
                    value = match, -- required, IIRC for getting selection (returns match).. though shouldn't it return the whole entry?!
                    match = match, -- PREFER THIS now that I have type hints

                    -- default action uses these to open to file + location
                    filename = match.file, -- default action uses these to jump to file location
                    lnum = match.start_line_base0 + 1,
                    -- TODO is col even used? is it for jumping to the location? if so I don't really need it, line (lnum) alone is fine
                    col = (match.start_column_base0 or 0) + 1, -- FYI assume 0 if None, again for uncovered_code chunks

                    -- valid = false -- true = hide this entry (or return nil for entire entry)
                }
                return entry
                -- optional second return value
            end,
        }),

        previewer = custom_buffer_previewer,
        sorter = sort_by_score,
        attach_mappings = function(prompt_bufnr, keymap)
            -- actions.select_default:replace(function()
            --     -- actions.close(prompt_bufnr)
            --     local selection = state.get_selected_entry()
            --     -- TODO jump to start line of match
            --     -- vim.api.nvim_command('vsplit ' .. link)
            -- end)
            -- keymap({ 'n' }, 'c', function()
            --     -- * add to Ask context! for future prompts
            -- end)
            -- FYI <tab> in insert mode normally allows multi-select, so if you need that then add it back, for now I want it to switch views too
            keymap({ 'i', 'n' }, '<S-Tab>', function()
                reverse_cycle_preview_content()

                local picker = state.get_current_picker(prompt_bufnr)
                picker:refresh_previewer()
            end)
            keymap({ 'i', 'n' }, '<Tab>', function()
                vim.notify("use Tab or Shift-Tab to cycle previewer")
            end)
            keymap({ 'i', 'n' }, '<Tab>', function()
                -- PRN add keymap to jump to specific view?
                cycle_preview_content()

                local picker = state.get_current_picker(prompt_bufnr)
                picker:refresh_previewer()
            end)
            return true
        end,
    })
    picker:find()
    show_model(picker.prompt_bufnr, pinned or "qwen")
end

return require('telescope').register_extension {
    exports = {
        ask_semantic_grep = semantic_grep_current_filetype_picker,
    },
}
