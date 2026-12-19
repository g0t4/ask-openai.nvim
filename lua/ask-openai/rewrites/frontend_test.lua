require("ask-openai.helpers.test_setup").modify_package_path()
local rewrites_frontend = require("ask-openai.rewrites.frontend")
-- FYI be careful how you import init.lua... must be same if imported in multiple spots (i.e. the tests)
local assert = require("luassert")

describe("test strip markdown from completion responses", function()
    local function test_strip_md_from_completion(input_text, expected_text)
        -- PRN how about create a class that can handle lines <=> text conversions on-demand so I don't have to think about it?
        local input_lines = vim.split(input_text, "\n")
        local output_lines = rewrites_frontend.strip_md_from_completion(input_lines)
        local output_text = table.concat(output_lines, "\n")
        assert.are.same(expected_text, output_text)
    end

    it("should remove markdown from a simple completion", function()
        local input_text = "```\nfoo\n```"
        local expected_text = "foo"
        test_strip_md_from_completion(input_text, expected_text)
    end)

    it("should remove markdown block with filetype specified", function()
        local input_text = "```python\nfoo\n```"
        local expected_text = "foo"
        test_strip_md_from_completion(input_text, expected_text)
    end)

    it("should not remove code blocks in the middle of the completion", function()
        -- i.e. when completing markdown content, maybe I should have a special check for that? cuz then wouldn't it be reasonable to even allow a full completion that is one code block?
        local input_text = "This is some text\n```\nprint('Hello World')\n```\nfoo the bar"
        test_strip_md_from_completion(input_text, input_text)
    end)
end)

describe("rewrite completion stats", function()
    it("shows split vLLM reports in virtual text after the transport drains", function()
        local completion = require("ask-openai.backends.accumulated_completion").new()
        local wrapped = require("ask-openai.backends.sse_wrapped")
        completion:add_sse(wrapped.new({ metrics = { time_to_first_token_ms = 20, generation_time_ms = 100 } }))
        completion:add_sse(wrapped.new({ usage = { prompt_tokens = 10, completion_tokens = 11,
            prompt_tokens_details = { cached_tokens = 8 } } }))
        local ns = vim.api.nvim_create_namespace("test-rewrite-stats")
        local buf = vim.api.nvim_get_current_buf()
        local previous = rewrites_frontend.displayer
        rewrites_frontend.last_request = { curl_accum = completion }
        rewrites_frontend.displayer = { window = { window_id = vim.api.nvim_get_current_win() },
            marks = { buffer_number = buf, namespace_id = ns } }
        rewrites_frontend.on_curl_exited_successfully(completion)
        local marks
        vim.wait(500, function()
            marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
            return #marks > 0
        end)
        rewrites_frontend.displayer = previous
        rewrites_frontend.last_request = nil
        vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
        local performance = rewrites_frontend.response.performance
        local status = require("ask-openai.perf").format_stats_for_lualine(performance)
        assert.is_truthy(status:find("out@100tok/s", 1, true), status)
        assert.equals(1, #marks)
        local text = vim.inspect(marks[1][4].virt_text)
        for _, expected in ipairs({ "8cached", "2@≈100tok/s", "11@100tok/s", "TTFT 20.0ms" }) do
            assert.is_truthy(text:find(expected, 1, true), text)
        end
    end)
end)

describe("streaming rewrite previews", function()
    local curl = require("ask-openai.backends.curl")
    local wrapped = require("ask-openai.backends.sse_wrapped")
    local frontend = rewrites_frontend
    local draws, request

    local function send(delta)
        curl.publish_sse(request, frontend, wrapped.new({ choices = { { delta = delta } } }))
    end

    local function drain()
        local done = false
        vim.schedule(function() done = true end)
        assert.is_true(vim.wait(500, function() return done end))
    end

    before_each(function()
        frontend.cleanup_after_cancel()
        draws, request = {}, {}
        frontend.last_request = request
        frontend.selection = { original_text = "original" }
        frontend.displayer = {
            clear_extmarks = function() end,
            on_response = function(_, _, lines, line_diff)
                table.insert(draws, { text = table.concat(lines, "\n"), line_diff = line_diff or false })
            end,
        }
    end)

    after_each(function()
        frontend.cleanup_after_cancel()
        frontend.last_request = nil
        frontend.selection = nil
    end)

    it("coalesces bursts, waits for newlines on long edits and flushes the exact tail", function()
        send({ reasoning = "thinking" })
        send({ content = "  start" })
        send({ content = string.rep("\nline", 9) })
        drain()
        assert.equals(1, #draws)
        assert.is_true(frontend.response.completion == request.curl_accum)
        assert.equals("thinking", request.curl_accum.reasoning_content)
        assert.equals(1, frontend.response.performance.num_deltas_reasoning)
        send({ content = " more" })
        drain()
        assert.equals(1, #draws)
        send({ content = "\n  last" })
        drain()
        assert.equals(2, #draws)
        send({ content = "  " })
        send({})
        frontend.on_curl_exited_successfully(request.curl_accum)
        drain()
        assert.equals(3, #draws)
        assert.equals("  start" .. string.rep("\nline", 9) .. " more\n  last  ", draws[3].text)
        assert.equals(5, frontend.response.performance.num_deltas_content)
    end)

    it("switches to line diffs after a slow preview and restores word highlights at EOF", function()
        local draw = frontend.displayer.on_response
        frontend.displayer.on_response = function(...)
            draw(...)
            vim.uv.sleep(10)
        end
        send({ content = "first" })
        drain()
        send({ content = "\nsecond" })
        drain()
        assert.is_true(draws[2].line_diff)
        assert.is_not_nil(frontend.response.next_preview_ns)
        frontend.on_curl_exited_successfully(request.curl_accum)
        drain()
        assert.is_false(draws[3].line_diff)
        assert.equals(draws[2].text, draws[3].text)
    end)

    it("drops a queued preview on cancellation", function()
        send({ content = "stale" })
        local displayer = frontend.displayer
        frontend.cleanup_after_cancel()
        frontend.displayer = displayer
        send({ content = "late" })
        frontend.on_curl_exited_successfully(request.curl_accum)
        drain()
        assert.is_nil(frontend.response.completion)
        assert.is_nil(frontend.response.performance.total_duration_ms)
        assert.equals(0, #draws)
    end)
end)

describe("accepting a rewrite in a buffer", function()
    local Displayer = require("ask-openai.rewrites.displayer")
    local Selection = require("ask-openai.helpers.selection")
    local frontend = rewrites_frontend
    local function apply(original, content)
        local buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_set_current_buf(buf)
        local lines = { "before", unpack(original) }
        table.insert(lines, "after")
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
        frontend.selection = Selection:new(original, 2, 1, #original + 1, 1)
        frontend.displayer = Displayer:new()
        frontend.response.completion = { content = content }
        frontend.displayer:on_response(frontend.selection, frontend.response:split_lines())
        frontend.displayer:clear_extmarks()
        frontend.accept_rewrite()
        local result = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        vim.api.nvim_buf_delete(buf, { force = true })
        return result
    end

    it("does not leave a second placeholder or copy blanks from the selection", function()
        assert.same({ "before", "new", "after" }, apply({ "", "old", "  " }, "new"))
    end)

    it("keeps model-provided blank lines and spaces exactly", function()
        assert.same({ "before", "", "  new  ", "", "after" }, apply({ "old" }, "\n  new  \n"))
    end)

    it("removes only the outer fence and leaves interior blank lines", function()
        assert.same({ "before", "  x", "", "after" }, apply({ "old" }, "```lua\n  x\n\n```\n"))
    end)
end)

it("restores only the previewed rows if another edit moves the placeholder", function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "first", "old", "", "last" })
    local selection = require("ask-openai.helpers.selection"):new({ "old", "" }, 2, 1, 3, 1)
    local displayer = require("ask-openai.rewrites.displayer"):new()
    displayer:on_response(selection, { "new" })
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "unrelated" })
    displayer:clear_extmarks()
    displayer:replace_preview(displayer.original_lines)
    assert.same({ "unrelated", "first", "old", "", "last" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    vim.api.nvim_buf_delete(buf, { force = true })
end)
