-- E2E regression test: open AskAgent, run a few turns, close with F8
-- (close_agent_windows), then reopen -- the user input window MUST come back.
--
-- Bug this guards: the token badge's buffer ("AskAgentStatus") is unlisted and
-- survived window close invisibly; on reopen a NEW badge tried
-- nvim_buf_set_name with the same name => E95 "Buffer with this name already
-- exists", thrown mid-open BEFORE the input window was created, so :AskAgent
-- silently produced a chat window with no (blue) input box, forever.
--
-- Uses the fake model server (scripted SSE chunks) so this runs headless,
-- deterministically, and without burning real tokens.

require("ask-openai.helpers.test_setup").modify_package_path()
local frontend = require("ask-openai.agents.frontend")

-- * Register the AskAgent user command etc. without loading the full plugin
--   (full init pulls in telescope via rag, unavailable headless)
frontend.setup()

local assert = require("luassert")
local describe = require("devtools.tests.describe")

local fake = require("ask-openai.agents.fake_model_server")

--- Wait for a condition to become true, polling every `poll_ms` milliseconds.
---@param predicate fun(): boolean
---@param timeout_ms number
---@param poll_ms? number
---@return boolean success
local function wait_for(predicate, timeout_ms, poll_ms)
    poll_ms = poll_ms or 50
    local start_time = vim.uv.hrtime() / 1e6
    while true do
        if predicate() then
            return true
        end
        local elapsed = vim.uv.hrtime() / 1e6 - start_time
        if elapsed >= timeout_ms then
            return false
        end
        vim.wait(poll_ms)
    end
end

--- Count buffers whose name tail is "AskAgentStatus" (scratch buffer names read
--- back as absolute paths, hence the tail comparison).
---@return integer count
local function count_badge_buffers()
    local count = 0
    for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
        local is_valid = vim.api.nvim_buf_is_valid(bufnr)
        local name_tail = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":t")
        local is_badge_buffer = is_valid and name_tail == "AskAgentStatus"
        if is_badge_buffer then
            count = count + 1
        end
    end
    return count
end

--- Are BOTH agent windows currently open?
---@return boolean chat_open, boolean input_open
local function agent_windows_state()
    local chat_window = frontend.chat_window
    local input_window = frontend.user_input_window
    local chat_open = chat_window ~= nil and chat_window:_is_window_open()
    local input_open = input_window ~= nil and input_window:_is_window_open()
    return chat_open, input_open
end

--- Run one full :AskAgent turn against the fake server and wait for completion.
---@param prompt string
local function run_turn_and_wait(prompt)
    vim.cmd(string.format("AskAgent /norag %s", prompt))
    local turn_finished = wait_for(function()
        local chat_window = frontend.chat_window
        return chat_window ~= nil and not chat_window._agent_is_running
    end, 10000, 25)
    assert.is_true(turn_finished, "agent turn did not finish within timeout (prompt: " .. prompt .. ")")
end

describe("E2E - reopen after F8 close (regression: E95 badge buffer)", function()
    ---@type string[]
    local notify_messages = {}
    local original_notify = vim.notify

    before_each(function()
        -- * capture EVERY notification (any level) so an E95 surfacing as a
        --   warn/error -- or even a print-style notify -- fails the test
        notify_messages = {}
        vim.notify = function(msg, level, opts)
            table.insert(notify_messages, tostring(msg))
            return original_notify(msg, level, opts)
        end

        -- * scripted model: content + finish(with timings => token count badge)
        fake.reset()
        fake.install()
        fake.set_model_name("fake-test-model")
        fake.set_chunk_delay_ms(1)
        local reply_script = {
            fake.content_chunk("Hello from the fake model"),
            fake.finish_chunk("stop", {
                prompt_n = 10,
                predicted_n = 5,
                prompt_per_second = 100,
                predicted_per_second = 50,
                cache_n = 0,
            }),
        }
        fake.script("reply", reply_script)
        fake.use_script("reply")
    end)

    after_each(function()
        vim.notify = original_notify
        fake.uninstall()
        fake.clear_scripts()
        fake.reset()

        -- * leave no agent state behind: close windows, drop instances and
        --   wipe their buffers so the next run starts clean
        pcall(function() frontend.close_agent_windows() end)
        frontend.chat_window = nil
        frontend.user_input_window = nil
        for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
            local is_valid = vim.api.nvim_buf_is_valid(bufnr)
            local name_tail = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":t")
            local is_agent_buffer = is_valid
                and (name_tail == "AskAgentStatus"
                    or name_tail == "AskAgentMessages"
                    or name_tail == "AskAgentInput")
            if is_agent_buffer then
                pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
            end
        end
    end)

    it("reopens both windows after F8 close without E95, across multiple turns", function()
        -- * round 1: opens chat + input, fake reply completes
        run_turn_and_wait("first message")
        local chat_open, input_open = agent_windows_state()
        assert.is_true(chat_open, "chat window should be open after first turn")
        assert.is_true(input_open, "user input window should be open after first turn")
        assert.is_not_nil(frontend.chat_window._last_token_count,
            "token count should be known after the first completed turn")

        -- * round 2: same trace, badge re-renders (buffer already exists!)
        run_turn_and_wait("second message")
        assert.are_equal(1, count_badge_buffers(),
            "exactly one AskAgentStatus buffer should exist during a session")

        -- * F8: stop + close everything
        frontend.close_agent_windows()
        chat_open, input_open = agent_windows_state()
        assert.is_false(chat_open, "chat window should be closed after F8")
        assert.is_false(input_open, "input window should be closed after F8")

        -- * THE REGRESSION: reopening used to raise E95 from the badge buffer
        --   and bail before the input window was ever created
        run_turn_and_wait("reopen message")
        chat_open, input_open = agent_windows_state()
        assert.is_true(chat_open, "chat window should reopen after F8 close")
        assert.is_true(input_open,
            "REGRESSION: user input window must reopen after F8 close (E95 badge buffer bug)")

        -- * badge buffer is reused, never duplicated
        assert.are_equal(1, count_badge_buffers(),
            "reopening must reuse the existing AskAgentStatus buffer, not create a second one")

        -- * no notification may mention the E95 symptom, whatever level it came through
        for _, message in ipairs(notify_messages) do
            local mentions_duplicate_buffer = message:find("already exists", 1, true) ~= nil
                or message:find("E95", 1, true) ~= nil
            assert.is_false(mentions_duplicate_buffer,
                "unexpected duplicate-buffer error notified: " .. message)
        end
    end)
end)
