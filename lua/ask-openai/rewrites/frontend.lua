local buffers = require("ask-openai.helpers.buffers")
local local_share = require("ask-openai.config.local_share")
local models = require("ask-openai.config.models")
local config = require("ask-openai.config")
local curl = require("ask-openai.backends.curl")
local log = require("devtools.logs.logger").universal()
local text_helpers = require("ask-openai.helpers.text")
local Selection = require("ask-openai.helpers.selection")
local Displayer = require("ask-openai.rewrites.displayer")
local CurrentContext = require("ask-openai.frontends.context")
local TxChatMessage = require("ask-openai.agents.messages.tx")
local files = require("ask-openai.helpers.files")
local rag_client = require("ask-openai.rag.client")
local CurlRequest = require("ask-openai.backends.curl_request")
local stats_display = require("ask-openai.status.completion_stats")
local tool_router = require("ask-openai.tools.router")
local model_params = require("ask-openai.agents.models.params")
local discovery = require("ask-openai.backends.discovery")
local MessageBuilder = require("ask-openai.rewrites.message_builder")
local harmony = require("ask-openai.backends.models.gptoss.tokenizer").harmony
local rag_instructions = require("ask-openai.frontends.prompts.rag_instructions")
local prompt_parser = require("ask-openai.frontends.context.prompt_parser")
local RewritePerformance = require("ask-openai.rewrites.performance")
local perf = require("ask-openai.perf")
local SSEWrapped = require("ask-openai.backends.sse_wrapped")

---@class RewriteFrontend : StreamingFrontend
local RewriteFrontend = {}

-- Initialize selection position variables at module level
---@type Selection|nil
RewriteFrontend.selection = nil

local function clear_response()
    RewriteFrontend.response = {
        rendered_bytes = 0,
        start_ns = perf.get_time_in_ns(),
        performance = RewritePerformance:new(),
    }

    function RewriteFrontend.response:split_lines()
        local lines = text_helpers.split_lines(self.completion and self.completion.content or "")
        lines = RewriteFrontend.strip_md_from_completion(lines)
        lines = RewriteFrontend.preserve_new_lines_around(RewriteFrontend.selection.original_text, lines)
        -- TODO look into extra blank line after, happens all the time
        return lines
    end

    return RewriteFrontend.response
end
clear_response()

function RewriteFrontend.strip_md_from_completion(lines)
    local isFirstLineStartOfCodeBlock = lines[1]:match("^```(%S*)$")
    local isLastLineEndOfCodeBlock = lines[#lines]:match("^```")

    if isLastLineEndOfCodeBlock then
        table.remove(lines, #lines)
    end
    if isFirstLineStartOfCodeBlock then
        table.remove(lines, 1)
    end
    return lines
end

---@param original_code string - selected text to rewrite
---@param suggestion_lines table<string>
function RewriteFrontend.preserve_new_lines_around(original_code, suggestion_lines)
    -- * Ensure preserve blank line at start of original (aka selection)
    local original_lines = text_helpers.split_lines(original_code)
    local original_first_line = original_lines[1]
    local suggestion_first_line = suggestion_lines[1]

    local original_starts_with_newline = original_first_line:match("^%s*$")
    local suggestion_starts_with_newline =
        suggestion_first_line == nil or suggestion_first_line:match("^%s*$")

    if original_starts_with_newline and not suggestion_starts_with_newline
    then
        table.insert(suggestion_lines, 1, original_first_line) -- add back the blank line at start
    end

    -- * Ensure trailing new line is retained (if present)
    local original_last_line = original_lines[#original_lines]
    local suggestion_last_line = suggestion_lines[#suggestion_lines]
    local original_ends_with_newline = original_last_line:match("^%s*$")
    local suggestion_ends_with_newline =
        suggestion_last_line == nil or suggestion_last_line:match("^%s*$")

    if original_ends_with_newline and not suggestion_ends_with_newline then
        table.insert(suggestion_lines, original_last_line)
    end

    return suggestion_lines
end

-- Keep token previews cheap for small edits. After a slow frame or a long
-- rewrite, wait for another line (with a fallback for very long single lines).
local LINE_PREVIEW_AFTER = 10
local FRAME_BUDGET_NS = 8 * 1000 * 1000
local MAX_PENDING_BYTES = 512
local SLOW_PREVIEW_INTERVAL_NS = 100 * 1000 * 1000

local function queue_preview(response, displayer, flush)
    if flush then response.finished = true end
    if response.preview_pending then return end
    local content = response.completion.content or ""
    if flush and #content == response.rendered_bytes and not response.line_diff then return end
    if not flush and response.next_preview_ns and vim.uv.hrtime() < response.next_preview_ns then return end
    if not flush and response.batch_by_line and #content - response.rendered_bytes < MAX_PENDING_BYTES
        and not content:find("\n", response.rendered_bytes + 1, true) then
        return
    end

    -- A single read can deliver many events. Split and diff only the latest state.
    response.preview_pending = true
    vim.schedule(function()
        response.preview_pending = false
        if RewriteFrontend.displayer ~= displayer or RewriteFrontend.response ~= response then return end
        local latest = response.completion.content or ""
        if latest == "" then
            displayer:show_green_preview_text(RewriteFrontend.selection, response.performance:preview_summary())
            return
        end
        local start = vim.uv.hrtime()
        local lines = response:split_lines()
        -- EOF upgrades even a queued line preview to the final word diff.
        displayer:on_response(RewriteFrontend.selection, lines, response.line_diff and not response.finished)
        response.rendered_bytes = #latest
        local slow = vim.uv.hrtime() - start >= FRAME_BUDGET_NS
        if response.next_preview_ns or (slow and response.line_diff) then
            response.next_preview_ns = start + SLOW_PREVIEW_INTERVAL_NS
        end
        response.line_diff = response.line_diff or slow
        response.batch_by_line = response.batch_by_line or #lines >= LINE_PREVIEW_AFTER or slow
    end)
end

---@type OnParsedSSE
function RewriteFrontend.on_parsed_data_sse(_, completion, content_added, reasoning_added)
    local displayer = RewriteFrontend.displayer
    if not displayer or not RewriteFrontend.last_request or RewriteFrontend.last_request.curl_accum ~= completion then return end
    local response = RewriteFrontend.response
    response.completion = completion
    if not (content_added or reasoning_added) then return end
    response.performance:token_arrived(content_added, reasoning_added)
    if content_added or (completion.content or "") == "" then
        queue_preview(response, displayer, false)
    end
end

---@type OnCurlExitedSuccessfully
function RewriteFrontend.on_curl_exited_successfully(completion)
    local displayer = RewriteFrontend.displayer
    if not displayer or not completion then return end
    local response = RewriteFrontend.response
    if not RewriteFrontend.last_request or RewriteFrontend.last_request.curl_accum ~= completion then return end
    if response.completion then queue_preview(response, displayer, true) end
    response.performance:overall_done()
    local stats = completion:stats()
    response.performance.stats = stats
    if not stats then return end
    vim.schedule(function()
        -- The user may already have cancelled, switched buffers or started another rewrite.
        if RewriteFrontend.displayer ~= displayer then return end
        local win, marks = displayer.window.window_id, displayer.marks
        if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= marks.buffer_number then return end
        local chunks = stats_display.virtual_text(stats)
        if #chunks == 0 then return end
        local row = math.max(0, vim.api.nvim_win_get_cursor(win)[1] - 2)
        vim.api.nvim_buf_set_extmark(marks.buffer_number, marks.namespace_id, row, 0, {
            virt_text = chunks,
            virt_text_pos = "eol",
            hl_mode = "combine",
        })
    end)
end

function RewriteFrontend.accept_rewrite()
    RewriteFrontend.stop_streaming = true -- go ahead and stop with whatever has been generated so far
    RewriteFrontend.displayer = nil

    -- Freeze the accepted text before any further events can reach the request.
    local lines = RewriteFrontend.response:split_lines()
    local selection = RewriteFrontend.selection
    vim.schedule(function()
        if RewriteFrontend.selection ~= selection then return end

        -- log:info("Accepted rewrite (inserted lines, sanitized): ", table.concat(lines, "\n"))

        -- FYI this may not be a problem with the linewise only mode that I setup for now with the streaming diff
        -- notes about not replacing last character of selection
        --   select some text, i.e. viw => then <leader>rw => notice it doesn't show the char that was under the cursor as selected
        --     technically it wasn't selected, so possibly start selecting one more (cursor on char AFTER last char in selection)
        --     that's b/c the cursor is to the left of the char it is over...
        --     so, why not get used to selecting one more after...
        --     there are some settings in vim/nvim I should investigate for this
        --   working right now:
        --     linewise visual selections that end on an empty line work fine
        --     select thru end of current line (v$)
        --     AFAICT only when I select charwise do I have issues
        --       again that is when I wanna move the cursor to cover char AFTER end of selection I want
        --   DONT TRY A QUICK FIX.. try to change how you select first

        -- Insert (replace) the text right on the empty line added by the Displayer (it already removed the original lines)
        vim.api.nvim_buf_set_text(
            0, -- Current buffer
            RewriteFrontend.selection:start_line_0indexed(), -- Zero-indexed
            -- set start col to zero always, b/c right now only support full line
            0, -- Zero-indexed
            RewriteFrontend.selection:start_line_0indexed(), -- Zero-indexed
            -- set end line to zero always, b/c right now only support full line
            0, -- Zero-indexed, end-exclusive column
            lines
        )

        clear_response()
    end)
end

function RewriteFrontend.abort_last_request()
    RewriteFrontend.stop_streaming = true -- HACK to stop streaming simulations too

    -- Detach before cancellation. A new displayer can be waiting for RAG
    -- while callbacks from the previous HTTP request are still arriving.
    local request = RewriteFrontend.last_request
    RewriteFrontend.last_request = nil
    CurlRequest.terminate(request)
    if RewriteFrontend.rag_cancel then
        RewriteFrontend.rag_cancel()
    end

    if RewriteFrontend.displayer ~= nil then
        RewriteFrontend.displayer:clear_extmarks()
    end
end

function RewriteFrontend.cleanup_after_cancel()
    RewriteFrontend.abort_last_request()
    RewriteFrontend.displayer = nil

    clear_response()
end

---@param opts {args:string}
local function ask_rewrite_command(opts)
    RewriteFrontend.abort_last_request()

    local selection = Selection.get_visual_selection_for_current_window()

    local user_prompt = opts.args
    local file_relative_path = files.get_current_file_relative_path()

    -- Store selection details for later use
    RewriteFrontend.selection = selection
    clear_response()
    perf.register("rewrite", RewriteFrontend.response.performance)
    RewriteFrontend.displayer = Displayer:new(RewriteFrontend.accept_rewrite, RewriteFrontend.cleanup_after_cancel)
    RewriteFrontend.displayer:set_keymaps()

    -- TODO revisit messaging around:
    -- TODO fix issues with indentation? not sure this is concrete!
    -- TODO gptoss prompt review:
    --   TODO review system (dev) message vs user message...
    --     ? incomplete code (not to generate surrounding code if I didn't select it to start!)
    --     markdown code block prohibition... should I flip this and assert it should be there?
    --        only one code block and it should be added always?
    --        this might help structure the response in a more intuitive way!
    --        I already strip it around full response
    --        I could add logic to strip multiple
    --   TODO be assertive
    --   TODO do not strive for concise instructions, explain it well
    --   TODO track gptoss specific instructions (dev msg, user msg, etc)?
    --   TODO review indentation instructions
    --      explain when there is a selection, that has indentation carefully preserved
    --      TODO document examples of problematic indentation (flag them) in my dataset repo
    --        TODO reproduce? cases where response preview looks correct for indentation, but then de-indents on accept?

    local markdown_exclusion = "\n- DO NOT wrap answers in markdown code blocks, which"
        .. " means no triple backticks like ``` nor single backtick like ` ."
    if file_relative_path:match(".*.md$") then
        markdown_exclusion = ""
    end

    local system_prompt = "## Ground rules:"
        .. "\n- Follow the user's instructions carefully."
        .. markdown_exclusion
        .. "\n- Do not explain answers, just give me code."
        .. "\n- Respect indentation when modifying code."
        .. "\n- Prefer meaningful names for variables, functions, etc. Avoid ambiguous names."

    local always_include = {
        yanks = true,
        project = true,
    }
    local context = CurrentContext:items(user_prompt, always_include)

    -- make sure to remove slash commands like /yanks (hence cleaned_prompt)
    local user_prompt = context.cleaned_prompt
    local code_context = ""
    local code_caveat = ""
    local code = selection.original_text
    local explainer = ""
    if code ~= nil and code ~= "" then
        explainer = "Please rewrite the following code selection. My editor will replace the selected code with your response. Here is my request:"
        local start_line = (selection._start_line_0indexed or 0) + 1
        local end_line = (selection._end_line_0indexed or 0) + 1
        local line_info = start_line == end_line
            and ("(line: " .. start_line .. ")")
            or ("(lines: " .. start_line .. "-" .. end_line .. ")")

        local file_extension = file_relative_path:match("%.([^%.]+)$") or ""
        -- FYI don't bother with making a link out of file_relative_path... agents don't need that and neither do humans... and your markdown parser/color-er can always detect most of these to color them if you really want that
        code_context = "I selected from " .. file_relative_path .. " " .. line_info
            .. "\n```" .. file_extension
            .. "\n" .. code
            .. "\n```"

        code_caveat = "\n\nThis is not necessarily a complete selection of nearby code, this is just the part I want help with. Preserve indentation!"
        -- TODO add separate reasoning level for rewrites/agents vs predictions... that should help here and with tool calls too!
        -- * response indentation:
        -- - ALTERNATIVELY, if I could show more of the surrounding code, that would likely help too/instead
        -- - FYI mentioning "carefully preserved indentation" resulted in the model not generating markdown wrapers and explanations! (gptoss120b)
        --   - btw I strip out markdown blocks so really, I don't care anymore if those are present in the response!
        -- - FYI gptoss120b w/ medium reasoning + caveat is working well
        --   - cannot get low reasoning to work well
    else
        -- IIRC help w/o a selection (i.e. think of this as AskWrite w/o needing to distinguish Write vs Rewrite)
        --  filename gives context if nothing else is provided, i.e. provides context for what language to write!
        explainer = "I want you to write some code for me. Your response will be inserted into my editor where my cursor resides. Here is my request:"
        -- PRN if I have trouble in non-code files like a text file or markdown... I can change verbiage, but I am sure the model will handle it just fine based on filetype
        code_context = "I am working on this file: " .. file_relative_path
    end

    ---@param rag_matches LSPRankedMatch[]
    local function then_send_rewrite(rag_matches)
        local messages = {
            TxChatMessage:system(system_prompt)
        }

        if context.includes.current_file then
            local message = MessageBuilder:new()
                :plain_text("FYI, here is the entire file where the selection resides so you can see surrounding context.")
                :md_current_buffer()
                :to_user_message()

            table.insert(messages, message)
        end
        if context.includes.yanks and context.yanks then
            table.insert(messages, TxChatMessage:user_context(context.yanks.content))
        end
        if context.includes.project and context.project then
            -- TODO does any of this belong in the system_message?
            vim.iter(context.project)
                :each(function(value)
                    table.insert(messages, TxChatMessage:user_context(value.content))
                end)
        end
        rag_instructions.add_auto_user_message(messages, rag_matches)

        local user_message = explainer .. "\n" .. user_prompt .. "\n\n" .. code_context .. code_caveat
        table.insert(messages, TxChatMessage:user(user_message))

        -- TODO look into a request builder like with CurlParamsBuilder in FimRequestBuilder
        local generic_body = {
            -- set messages here so that we can modify messages in the model specific request customization (i.e. prefill assistant message as last msg)
            messages = messages,
            model = "", -- irrelevant for llama-server
        }

        local model = config.get_rewrite_model()
        local reasoning_level = context.includes:get_reasoning_level() or config.get_rewrite_reasoning_level()
        local base_url = config.get_base_url(model)
        local endpoint_model_info = discovery.get(base_url)

        RewriteFrontend.last_request = CurlRequest:new({
            body = model_params.body_for(model, generic_body, reasoning_level, endpoint_model_info),
            base_url = base_url,
            endpoint = CompletionsEndpoints.v1_chat_completions,
            type = "rewrite",
        })
        curl.spawn(RewriteFrontend.last_request, RewriteFrontend)
    end

    if config.is_rag_enabled() and rag_client.is_rag_supported_in_current_file() then
        local this_rag_request_id, rag_cancel -- declare in advance for closure

        ---@param rag_response SemanticGrepWithTimeoutResponseObj
        function on_rag_response(rag_response)
            -- * make sure prior (canceled) rag request doesn't still respond
            if RewriteFrontend.rag_request_id ~= this_rag_request_id then
                log:trace("possibly stale rag results, skipping: " .. vim.inspect({
                    last_rag_request_id = RewriteFrontend.rag_request_id,
                    this_rag_request_id = this_rag_request_id,
                }))
                return
            end
            -- ** DO NOT LOOK AT A RESPONSE (neither isError nor matches) IF IT IS NOT FOR THE LATEST REQUEST!

            if rag_response.result.isError then
                log:error("RAG failed in RewriteFrontend")
                vim.notify("RAG failed in RewriteFrontend, skipping RAG " .. vim.inspect(rag_response))
            end

            if RewriteFrontend.rag_cancel == nil then
                log:error("rag appears canceled, skipping on_rag_response...")
                return
            end

            RewriteFrontend.response.performance:rag_done()
            then_send_rewrite(rag_response.result.rag_matches)
        end

        RewriteFrontend.response.performance:rag_started()

        this_rag_request_id, rag_cancel = rag_client.context_query_rewrites(user_prompt, code_context, nil, on_rag_response)
        RewriteFrontend.rag_cancel = function()
            log:warn("canceling RAG")
            RewriteFrontend.rag_cancel = nil
            RewriteFrontend.rag_request_id = nil
            rag_cancel()
        end

        RewriteFrontend.rag_request_id = this_rag_request_id
    else
        RewriteFrontend.rag_cancel = nil
        RewriteFrontend.rag_request_id = nil
        -- PRN add a promise fwk in here
        then_send_rewrite({})
    end
end

RewriteFrontend.stop_streaming = false
local function simulate_streaming_rewrite_command(opts)
    -- use this for timing and to test streaming diff!

    RewriteFrontend.abort_last_request()
    RewriteFrontend.last_request = CurlRequest:new({ body = {}, base_url = "base", endpoint = CompletionsEndpoints.v1_chat_completions, })
    vim.cmd("normal! 0V60jV") -- down 5 lines from current position, 2nd v ends selection ('< and '> marks now have start/end positions)
    vim.cmd("normal! 59k") -- put cursor back before next steps (since I used 5j to move down for end of selection range
    RewriteFrontend.selection = Selection.get_visual_selection_for_current_window()
    clear_response()
    RewriteFrontend.stop_streaming = false
    RewriteFrontend.displayer = Displayer:new(RewriteFrontend.accept_rewrite, RewriteFrontend.cleanup_after_cancel)
    RewriteFrontend.displayer:set_keymaps()

    local optional_thinking_text = [[<think>
foo the bar lorem ipsum toodle doodle banana bie foo the bar bar the foo and foo the bar and bbbbbb the foo the bar bar the
foobar and foo the bar bar foo the bar lorem ipsum toodle doodle banana bie foo the bar bar the foo and foo the bar and bbbbbb
the foo the bar bar the foobar and foo the bar bar foo the bar lorem ipsum toodle doodle banana bie foo the bar bar the foo
and foo the bar and bbbbbb the foo the bar bar the foobar and foo the bar bar
</think> ]]
    -- local rewritten_text = optional_thinking_text .. RewriteFrontend.selection.original_text .. "\nSTREAMING w/ THINKING CONTENT"
    -- local rewritten_text = M.selection.original_text .. "\nSTREAMING NEW CONTENT\nthis is fun"

    -- local jumble = RewriteFrontend.selection.original_text:gsub("(%S+)%s+(%S+)", "%1 (%2)")
    local jumble = table.concat(vim.fn.reverse(vim.split(RewriteFrontend.selection.original_text, "\n")))

    local harmony_gptoss_example =
        harmony.CHANNEL .. "analysis" ..
        harmony.MESSAGE .. [[User wrote "test". Likely just a test message. They might want ChatGPT to respond? We should respond politely. Maybe just say "Hello! How can I help?"]] ..
        harmony.END .. [[Hello! 👋 How can I assist you today?]]

    local rewritten_text = harmony_gptoss_example .. jumble .. "\nSIMULATED HARMONY EXAMPLE"

    -- FYI can split on new line to simulate streaming lines instead of words
    local all_words = vim.split(rewritten_text, " ")

    local fast_ms = 20
    local slow_ms = 50

    local request = RewriteFrontend.last_request
    local function stream_words(remaining_words)
        if request ~= RewriteFrontend.last_request or #remaining_words == 0
            or RewriteFrontend.stop_streaming
        then
            return
        end

        local cur_word = remaining_words[1]
        table.remove(remaining_words, 1)
        if #remaining_words > 0 then
            -- put back the space
            cur_word = cur_word .. " "
        end

        local simulated_sse = { choices = { { delta = { content = cur_word } } } }

        if #remaining_words == 0 then
            -- fake stats on last SSE
            simulated_sse.timings = {
                cache_n = 1000,
                predicted_per_second = 120,
                predicted_n = 100,
                prompt_per_second = 200,
                prompt_n = 400,
            }
        end
        curl.publish_sse(request, RewriteFrontend, SSEWrapped.new(simulated_sse))
        if #remaining_words == 0 then
            RewriteFrontend.on_curl_exited_successfully(request.curl_accum)
            return
        end

        -- delay and do next
        -- FYI can adjust interval to visually slow down and see what is happening with each chunk, s/b especially helpful with streaming diff
        vim.defer_fn(function() stream_words(remaining_words) end, fast_ms)
    end
    stream_words(all_words)
end

local function simulate_instant_rewrite_command(opts)
    RewriteFrontend.abort_last_request()
    RewriteFrontend.last_request = CurlRequest:new({ body = {}, base_url = "base", endpoint = CompletionsEndpoints.v1_chat_completions, })
    vim.cmd("normal! 0V6jV") -- down 5 lines from current position, 2nd v ends selection ('< and '> marks now have start/end positions)
    vim.cmd("normal! 5k") -- put cursor back before next steps (since I used 5j to move down for end of selection range
    RewriteFrontend.selection = Selection.get_visual_selection_for_current_window()
    clear_response()
    RewriteFrontend.displayer = Displayer:new(RewriteFrontend.accept_rewrite, RewriteFrontend.cleanup_after_cancel)
    RewriteFrontend.displayer:set_keymaps()

    local full_rewrite = RewriteFrontend.selection.original_text .. "\nINSTANT NEW LINE"
    local simulated_sse = {
        choices = { { delta = { content = full_rewrite } } },
        timings = {
            cache_n = 1000,
            predicted_per_second = 120,
            predicted_n = 100,
            prompt_per_second = 200,
            prompt_n = 400,
        }
    }
    curl.publish_sse(RewriteFrontend.last_request, RewriteFrontend, SSEWrapped.new(simulated_sse))
    RewriteFrontend.on_curl_exited_successfully(RewriteFrontend.last_request.curl_accum)
end

---@type ExplainError
function RewriteFrontend.explain_error(text)
    if not RewriteFrontend.displayer then
        log:warn("no displayer in RewriteFrontend", text)
        vim.notify("explain_error (no displayer): " .. text, vim.log.levels.ERROR)
        return
    end
    vim.schedule(function()
        RewriteFrontend.displayer:explain_error(RewriteFrontend.selection, text)
    end)
end

local function retry_last_rewrite_command()
    if RewriteFrontend.displayer then
        RewriteFrontend.displayer:reject()
    end

    local function run_last_command_that_started_with(filter)
        -- PRN if I like this, move it to devtools
        -- start typing the command, just like a user would:
        vim.fn.feedkeys(":" .. filter, "n")
        -- then hit Up to take last from the history
        -- and Enter to execute it
        vim.fn.feedkeys(vim.api.nvim_replace_termcodes("<Up><CR>", true, false, true), "n")
    end

    -- schedule so it runs after any cancel logic that is scheduled
    vim.schedule(function()
        -- for when the last command failed, try it again, i.e. you forgot to start server
        -- assume can just go back in history and grab it and run it
        -- by the way, AFAICT there's no way to search command history
        run_last_command_that_started_with('AskRewrite')
    end)
end

-- Completion for the AskRewrite command now delegated to the prompts module.

function RewriteFrontend.setup()
    vim.api.nvim_create_user_command(
        "AskRewrite",
        ask_rewrite_command,
        { range = true, nargs = "*", complete = prompt_parser.SlashCommandCompletion }
    )

    vim.keymap.set({ 'n', 'v' }, '<Leader>rw', ':<C-u>AskRewrite ', { noremap = true })

    vim.keymap.set({ 'n', 'v' }, '<Leader>rwf', ':<C-u>AskRewrite /file ', { noremap = true })

    -- prefill prompt for AskRewrite via AskAgent /tools
    local function ask_agent_change_current_file()
        -- TODO copy over solution here to suggest plugin and make it stream tokens into command line too!
        --   will likely need to clear command line given I typed in a prompt, but hard to say
        --   vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-u>", true, false, true), "m", false)

        local filename = files.get_file_relative_path()

        -- FYI I removed `/file` b/c the agent almost always looks up the file again anyways! so why not just have it do it to start with!
        --  if this leads to a slow down b/c the model does other things first then I can add back file contents...
        --  the reason I wanted to use this is b/c I think the full file is distracting the agent at times
        --  specifically, I suspect this might explain why Qwen randomly won't actually change the file but will show me new code (as if I will paste it in)
        --  seeing the full file before it asks might derail its focus on changing it with tools so I don't have to ask again!
        --   TODO does using file path only help Qwen reliably change with tools w/o asking twice?
        local precanned_prompt = string.format(':AskAgent /tools I want to change the current file %s ', vim.fn.shellescape(filename))
        -- FYI escaped is not necessary here but could be in other cases:
        -- precanned_prompt = precanned_prompt:gsub("\\", "\\\\"):gsub("\n", "\\n"):gsub("\r", "\\r")
        vim.api.nvim_feedkeys(precanned_prompt, "m", false)
    end

    -- DO NOT set noremap=true b/c now that you override `:` to open history editor this is broken with noremap=true b/c I have `:` in typekeys
    vim.keymap.set({ 'n', 'v' }, '<Leader>rf', ask_agent_change_current_file)

    vim.keymap.set({ 'n', 'v' }, '<Leader>ry', retry_last_rewrite_command)

    -- * simulations
    vim.api.nvim_create_user_command("AskRewriteSimulateInstant", simulate_instant_rewrite_command, {})
    vim.keymap.set({ 'n' }, '<Leader>rt', ':<C-u>AskRewriteSimulateInstant<CR>', { noremap = true })
    --
    vim.api.nvim_create_user_command("AskRewriteSimulateStream", simulate_streaming_rewrite_command, {})
    vim.keymap.set({ 'n' }, '<Leader>rs', ':<C-u>AskRewriteSimulateStream<CR>', { noremap = true })

    -- dump helpers while building this tooling - [a]sk [d]ump last [s]election
    vim.api.nvim_create_user_command("AskDumpLastSelection", buffers.dump_last_seletion_command, {})
    vim.api.nvim_set_keymap('n', '<Leader>ads', ':AskDumpLastSelection<CR>', { noremap = true })
    vim.api.nvim_set_keymap('v', '<Leader>ads', ':<C-u>AskDumpLastSelection<CR>', { noremap = true })

    -- FYI see notes in M.get_visual_selection about you don't want a lua func handler that calls dump
    -- also prints don't popup if they originated in a lua handler, whereas they do with a vim command
    --   thus w/ a cmd I get to see the vim.inspect(selection) with a pprint json like view of fields
end

return RewriteFrontend
