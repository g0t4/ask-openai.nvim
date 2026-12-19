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
        rewrites_frontend.displayer = { window = { window_id = vim.api.nvim_get_current_win() },
            marks = { buffer_number = buf, namespace_id = ns } }
        rewrites_frontend.on_curl_exited_successfully(completion)
        local marks
        vim.wait(500, function()
            marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
            return #marks > 0
        end)
        rewrites_frontend.displayer = previous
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
