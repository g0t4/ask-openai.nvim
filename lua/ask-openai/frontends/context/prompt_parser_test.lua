require('ask-openai.helpers.testing')
local prompt_parser = require("ask-openai.frontends.context.prompt_parser")
local skills = require("ask-openai.frontends.skills")
local recaps = require("ask-openai.frontends.recaps")
local describe = require("devtools.tests.describe")

describe("SlashCommandCompletion", function()
    local previous_skills
    local previous_list_recap_names
    local list_recap_names_call_count = 0

    before_each(function()
        previous_skills = skills.cached_skill_slash_commands
        skills.cached_skill_slash_commands = { "review-tests", "review.lua", "other-skill" }
        previous_list_recap_names = recaps.list_recap_names
        list_recap_names_call_count = 0
        recaps.list_recap_names = function()
            list_recap_names_call_count = list_recap_names_call_count + 1
            return { "alpha", "alpha-beta" }
        end
    end)

    after_each(function()
        skills.cached_skill_slash_commands = previous_skills
        recaps.list_recap_names = previous_list_recap_names
    end)

    it("matches slash-prefixed skill names", function()
        local result = prompt_parser.SlashCommandCompletion("/rev", "AskAgent /rev", 13)
        assert.same({ "/review-tests", "/review.lua" }, result)
        assert.same({ "/review-tests" },
            prompt_parser.SlashCommandCompletion("/review-tests", "AskAgent /review-tests", 22))
    end)

    it("treats pattern characters in the prefix literally", function()
        assert.same({ "/review.lua" },
            prompt_parser.SlashCommandCompletion("/review.", "AskAgent /review.", 17))
    end)

    it("includes skills alongside static and replacement commands", function()
        for _, lead in ipairs({ "", "/" }) do
            local result = prompt_parser.SlashCommandCompletion(lead, "AskAgent " .. lead, 10 + #lead)
            for _, candidate in ipairs({ "/review-tests", "/other-skill", "/low", "/cwd" }) do
                assert.is_true(vim.tbl_contains(result, candidate), "missing " .. candidate)
            end
        end
    end)

    -- FYI listing recap NAMES scans ~/knowledge/recaps and completion runs on EVERY
    -- keystroke, so the scan stays gated on a full "/resume_" lead
    it("only scans recap names once the lead includes all of /resume_", function()
        local leads_that_scan_recaps = { "/resume_", "/resume_alpha" }
        for _, lead in ipairs(leads_that_scan_recaps) do
            list_recap_names_call_count = 0
            prompt_parser.SlashCommandCompletion(lead, "AskAgent " .. lead, 10 + #lead)
            assert.are_equal(1, list_recap_names_call_count, "expected recap lookup for lead '" .. lead .. "'")
        end

        local leads_that_skip_recaps = { "", "/", "/r", "/re", "/res", "/resume", "to", "/to", "/tools", "/tools " }
        for _, lead in ipairs(leads_that_skip_recaps) do
            list_recap_names_call_count = 0
            prompt_parser.SlashCommandCompletion(lead, "AskAgent " .. lead, 10 + #lead)
            assert.are_equal(0, list_recap_names_call_count, "expected NO recap lookup for lead '" .. lead .. "'")
        end
    end)

    -- the bare /resume_ hint costs nothing (constant string), so it doubles as
    -- a discoverability reminder wherever it still matches the lead
    it("offers the bare /resume_ hint at the top level", function()
        for _, lead in ipairs({ "", "/", "/r", "/res", "/resume" }) do
            local result = prompt_parser.SlashCommandCompletion(lead, "AskAgent " .. lead, 10 + #lead)
            assert.is_true(vim.tbl_contains(result, recaps.RESUME_PREFIX),
                "missing resume hint for lead '" .. lead .. "'")
        end
    end)

    it("drops the bare hint once the lead is past /resume_", function()
        -- "/resume_alpha" does not match the hint, so the hint is not offered
        local result = prompt_parser.SlashCommandCompletion("/resume_alpha", "AskAgent /resume_alpha", 23)
        assert.is_false(vim.tbl_contains(result, recaps.RESUME_PREFIX))
        assert.is_true(vim.tbl_contains(result, recaps.RESUME_PREFIX .. "alpha"))
    end)

    it("offers repo recaps as /resume_ commands for a resume lead", function()
        local completions_for_resume_lead = prompt_parser.SlashCommandCompletion("/resume_", "AskAgent /resume_", 17)
        assert.is_true(vim.tbl_contains(completions_for_resume_lead, "/resume_alpha"))
        assert.is_true(vim.tbl_contains(completions_for_resume_lead, "/resume_alpha-beta"))
    end)
end)

describe("class ParseIncludes", function()
    it("new returns object with get_reasoning_level() function", function()
        local includes = prompt_parser.Includes.new({ reasoning_low = true })
        assert.is_function(includes.get_reasoning_level)
        assert.are_equal("low", includes:get_reasoning_level())
    end)
end)

describe("register_replacement_command", function()
    it("registers a command and replaces it during render", function()
        local test_replacer_called = false
        prompt_parser.register_replacement_command("/test_replace", function()
            test_replacer_called = true
            return "REPLACED_VALUE"
        end)

        local includes = prompt_parser.render("/test_replace foo bar")
        assert.is_true(test_replacer_called, "replacer function should be called when command is present")
        assert.are_equal("REPLACED_VALUE foo bar", includes.rendered_prompt)
    end)

    it("does not call replacer if command is absent (lazy evaluation)", function()
        local test_replacer_called = false
        prompt_parser.register_replacement_command("/test_lazy", function()
            test_replacer_called = true
            return "SHOULD_NOT_APPEAR"
        end)

        local includes = prompt_parser.render("foo bar")
        assert.is_false(test_replacer_called, "replacer function should NOT be called when command is absent")
        assert.are_equal("foo bar", includes.rendered_prompt)
    end)

    it("handles multiple occurrences of registered command", function()
        local count = 0
        prompt_parser.register_replacement_command("/test_multi", function()
            count = count + 1
            return "VAL"
        end)

        local includes = prompt_parser.render("/test_multi foo /test_multi bar /test_multi")
        assert.are_equal(1, count, "replacer should only be called once per render cycle")
        assert.are_equal("VAL foo VAL bar VAL", includes.rendered_prompt)
    end)

    pending("respects word boundaries for registered command (replacer currently runs on partial matches)", function()
        local test_replacer_called = false
        prompt_parser.register_replacement_command("/test_bound", function()
            test_replacer_called = true
            return "BOUND_VAL"
        end)

        local includes = prompt_parser.render("foo/test_bound bar")
        assert.is_false(test_replacer_called, "replacer should not be called without word boundary")
        assert.are_equal("foo/test_bound bar", includes.rendered_prompt)
    end)
end)

describe("render", function()
    describe("static", function()
        function ensure_detects(command, field)
            field = field or command
            describe("/" .. command, function()
                -- test slash command detection when the command appears at various positions
                local position_cases = {
                    { scenario = "start of prompt",                   prompt = "/" .. command .. " foo bar" },
                    { scenario = "start of prompt + spaces before",   prompt = "  /" .. command .. " foo bar" },
                    { scenario = "middle of prompt",                  prompt = "foo /" .. command .. " bar" },
                    { scenario = "end of prompt",                     prompt = "foo bar /" .. command },
                    { scenario = "end of prompt + spaces after",      prompt = "foo bar /" .. command .. "  " },
                    --
                    { scenario = "unchanged b/c on end of word",      prompt = "bar/" .. command,             unchanged = true },
                    { scenario = "unchanged b/c in middle of a word", prompt = "foo/" .. command .. "bar",    unchanged = true },
                    { scenario = "unchanged b/c in front of word",    prompt = "/" .. command .. "Foo",       unchanged = true },
                    --
                    -- * duplicate /command => strips all
                    -- FYI dup is a conundrum => only an issue if hits 2/3 of my gsub() calls...
                    --    else duplicates would be all trimmed w/in the same case (start gsub / middle gsub / end gsub)
                    --    basically I am covering edge cases of my implementation
                    --    TODO try tokenizing the prompt => get rid of whitespace headache?
                    {
                        scenario = "command duplicated - middle + end",
                        prompt = "foo bar /" .. command .. " /" .. command,
                    },
                    {
                        scenario = "command duplicated - start + middle",
                        prompt = "/" .. command .. " /" .. command .. " foo bar",
                    },
                    {
                        scenario = "command duplicated - start + end",
                        prompt = "/" .. command .. " foo bar /" .. command,
                    },
                    {
                        scenario = "command duplicated - start + middle + end",
                        prompt = "/" .. command .. " foo /" .. command .. " bar /" .. command
                    },
                }

                for _, case in ipairs(position_cases) do
                    it(case.scenario .. ": `" .. case.prompt .. "`", function()
                        local includes = prompt_parser.render(case.prompt)
                        if case.unchanged then
                            assert.is_false(includes[field], "includes." .. field .. " should be false")
                            assert.are_equal(case.prompt, includes.rendered_prompt)
                        else
                            assert.is_true(includes[field], ("includes.%s should be true"):format(field))
                            -- PRN remove? hack to ignore leading/trailing spaces on rendered_prompt
                            local rendered_prompt = includes.rendered_prompt:gsub("^%s+", ""):gsub("%s+$", "")
                            assert.are_equal("foo bar", rendered_prompt)
                        end
                    end)
                end
            end)
        end

        -- just add one test per, do not exercise tests of the parsing/stripping
        ensure_detects("yanks")

        -- reasoning level control (i.e. so can set this in skills!)
        ensure_detects("low", "reasoning_low")
        ensure_detects("medium", "reasoning_medium")
        ensure_detects("high", "reasoning_high")
        ensure_detects("off", "reasoning_off")

        ensure_detects("file", "current_file")
        ensure_detects("selection", "include_selection")
        ensure_detects("tools", "use_tools")
        ensure_detects("WIP_template", "apply_template_only")
        ensure_detects("norag")
    end)

    describe("/cwd", function()
        it("replaces /cwd with cwd at start of prompt", function()
            local cwd = vim.fn.getcwd()
            local includes = prompt_parser.render("/cwd foo bar")
            assert.are_equal(cwd .. " foo bar", includes.rendered_prompt)
        end)

        it("replaces /cwd with cwd in middle of prompt", function()
            local cwd = vim.fn.getcwd()
            local includes = prompt_parser.render("foo /cwd bar")
            assert.are_equal("foo " .. cwd .. " bar", includes.rendered_prompt)
        end)

        it("replaces /cwd with cwd at end of prompt", function()
            local cwd = vim.fn.getcwd()
            local includes = prompt_parser.render("foo bar /cwd")
            assert.are_equal("foo bar " .. cwd, includes.rendered_prompt)
        end)

        it("replaces multiple /cwd occurrences", function()
            local cwd = vim.fn.getcwd()
            local includes = prompt_parser.render("/cwd foo /cwd bar /cwd")
            assert.are_equal(cwd .. " foo " .. cwd .. " bar " .. cwd, includes.rendered_prompt)
        end)

        it("does not replace /cwd without word boundary", function()
            local includes = prompt_parser.render("foo/cwd bar")
            assert.are_equal("foo/cwd bar", includes.rendered_prompt)
        end)

        it("handles /cwd with leading whitespace", function()
            local cwd = vim.fn.getcwd()
            local includes = prompt_parser.render("  /cwd foo bar")
            assert.are_equal(cwd .. " foo bar", includes.rendered_prompt)
        end)

        it("handles /cwd with trailing whitespace", function()
            local cwd = vim.fn.getcwd()
            local includes = prompt_parser.render("foo bar /cwd  ")
            assert.are_equal("foo bar " .. cwd, includes.rendered_prompt)
        end)
    end)

    describe("repo path replacement commands", function()
        it("replaces /dotfiles with the dotfiles repo path", function()
            local dotfiles_dir = vim.fn.expand("~/repos/github/g0t4/dotfiles")
            local includes = prompt_parser.render("/dotfiles what is in here?")
            assert.are_equal(dotfiles_dir .. " what is in here?", includes.rendered_prompt)
        end)

        it("replaces /ask-openai.nvim with the ask-openai.nvim repo path", function()
            local ask_openai_dir = vim.fn.expand("~/repos/github/g0t4/ask-openai.nvim")
            local includes = prompt_parser.render("look at /ask-openai.nvim please")
            assert.are_equal("look at " .. ask_openai_dir .. " please", includes.rendered_prompt)
        end)

        it("treats the dot in /ask-openai.nvim literally", function()
            -- without escaping, the "." pattern could match "ask-openaiXnvim"
            local includes = prompt_parser.render("foo /ask-openaiXnvim bar")
            assert.are_equal("foo /ask-openaiXnvim bar", includes.rendered_prompt)
        end)
    end)

    describe("skills", function()
        local fake_name = "fake_poo"
        skills.cached_skill_slash_commands = { fake_name }
        -- skills._skill_paths_by_name[skill_name] = "/fake/skilly/poo" -- not required if injecting content into cache

        it("should detect and load skill commands", function()
            skills._skill_contents_by_name[fake_name] = "INJECTED SKILLY POO"
            local includes = prompt_parser.render("foo /" .. fake_name .. " bar")
            assert.are_equal("foo bar\nINJECTED SKILLY POO", includes.rendered_prompt)
        end)

        local function ensure_static_slash_command_is_identified(command, field)
            -- print(command)
            field = field or command
            it("/" .. command, function()
                skills._skill_contents_by_name[fake_name] = "INJECTED SKILLY POO /" .. command
                local includes = prompt_parser.render("foo /" .. fake_name .. " bar")
                assert.is_true(includes[field], "includes." .. field .. " should be true due to /" .. command .. " in skill content")
                assert.are_equal("foo bar\nINJECTED SKILLY POO", includes.rendered_prompt)
            end)
        end

        describe("support static slash commands", function()
            local cases = {
                { "yanks" },
                { "file",           "current_file" },
                { "tools",          "use_tools" },
                { "WIP_template",   "apply_template_only" },
                { "selection",      "include_selection" },
                { "norag" },
            }

            for _, case in ipairs(cases) do
                local command, field = case[1], case[2]
                ensure_static_slash_command_is_identified(command, field)
            end
        end)
    end)
end)
