require("ask-openai.helpers.test_setup").modify_package_path()
local assert = require "luassert"
local describe = require("devtools.tests.describe")

local recaps = require("ask-openai.frontends.recaps")
local prompt_parser = require("ask-openai.frontends.context.prompt_parser")

describe("recaps", function()
    local original_dir = recaps.RECAPS_DIR
    local tmp_dir

    --- Write a fixture recap file into the temporary directory.
    ---@param name string -- file stem (without .md)
    ---@param body string
    local function write_recap(name, body)
        local path = tmp_dir .. "/" .. name .. ".md"
        local file = io.open(path, "w")
        file:write(body)
        file:close()
    end

    before_each(function()
        tmp_dir = vim.fn.tempname()
        recaps.RECAPS_DIR = tmp_dir
        vim.fn.mkdir(tmp_dir, "p")
        write_recap("alpha", "ALPHA RECAP BODY")
        write_recap("alpha-beta", "ALPHA BETA RECAP BODY")
        write_recap("2026-12-10-window-work", "WINDOW WORK RECAP BODY")
        -- non-markdown files must be ignored by list_recap_names:
        local notes_path = tmp_dir .. "/notes.txt"
        local notes_file = io.open(notes_path, "w")
        notes_file:write("NOT A RECAP")
        notes_file:close()
    end)

    after_each(function()
        recaps.RECAPS_DIR = original_dir
        vim.fn.delete(tmp_dir, "rf")
    end)

    it("get_recaps_dir uses the shared directory", function()
        assert.are_equal(tmp_dir, recaps.get_recaps_dir())
    end)

    it("get_recaps_dir is nil when the recaps dir does not exist", function()
        vim.fn.delete(tmp_dir, "rf")
        assert.is_nil(recaps.get_recaps_dir())
    end)

    it("list_recap_names returns sorted markdown stems, ignoring other files", function()
        assert.are.same(
            { "2026-12-10-window-work", "alpha", "alpha-beta" },
            recaps.list_recap_names()
        )
    end)

    it("inlines a recap with its private path header, keeping the user's text", function()
        local expanded_text, matched_resume_names =
            recaps.expand_resume_slash_commands("/resume_alpha continue with the migration")

        assert.is_true(expanded_text:find("ALPHA RECAP BODY", 1, true) ~= nil)
        -- the header tells the agent where the recap lives (for /update_recap later):
        assert.is_true(expanded_text:find(tmp_dir .. "/alpha.md", 1, true) ~= nil)
        -- the user's "what I want to do next" text survives:
        assert.is_true(expanded_text:find("continue with the migration", 1, true) ~= nil)
        -- the command itself is gone:
        assert.is_false(expanded_text:find("/resume_alpha", 1, true) ~= nil)
        assert.is_true(matched_resume_names["alpha"])
    end)

    it("a lone /resume_<name> message becomes just the recap (header + body)", function()
        local expanded_text = recaps.expand_resume_slash_commands("/resume_alpha")
        assert.are.equal(
            "[Resumed thread - recap: " .. tmp_dir .. "/alpha.md]\nALPHA RECAP BODY",
            expanded_text
        )
    end)

    it("a stem that is a prefix of another never cross-matches", function()
        local expanded_text, matched_resume_names =
            recaps.expand_resume_slash_commands("/resume_alpha-beta go")

        assert.is_true(expanded_text:find("ALPHA BETA RECAP BODY", 1, true) ~= nil)
        assert.is_false(expanded_text:find("ALPHA RECAP BODY", 1, true) ~= nil)
        assert.is_nil(matched_resume_names["alpha"])
        assert.is_true(matched_resume_names["alpha-beta"])
    end)

    it("an unknown recap name errors and lists the available ones", function()
        local ok, err = pcall(recaps.expand_resume_slash_commands, "/resume_nope do stuff")
        assert.is_false(ok)
        local err_text = tostring(err)
        assert.is_true(err_text:find("nope", 1, true) ~= nil)
        assert.is_true(err_text:find("alpha", 1, true) ~= nil)
    end)

    it("a bare /resume_ with no name errors", function()
        local ok_trailing = pcall(recaps.expand_resume_slash_commands, "stuff /resume_")
        assert.is_false(ok_trailing)

        local ok_with_space = pcall(recaps.expand_resume_slash_commands, "stuff /resume_ name")
        assert.is_false(ok_with_space)
    end)

    it("does not attach private recaps mentioned in paths or quoted examples", function()
        local text = "see /tmp/resume_alpha and `/resume_alpha`"
        local expanded, matched = recaps.expand_resume_slash_commands(text)
        assert.are.equal(text, expanded)
        assert.is_nil(next(matched))
    end)

    it("text without any /resume_ command is returned unchanged", function()
        local expanded_text, matched_resume_names =
            recaps.expand_resume_slash_commands("plain text /tools all good")
        assert.are.equal("plain text /tools all good", expanded_text)
        assert.is_nil(next(matched_resume_names))
    end)

    it("two resume commands inline both recaps in deterministic (sorted) order", function()
        local expanded_text = recaps.expand_resume_slash_commands("/resume_alpha-beta and /resume_alpha")

        local alpha_position = expanded_text:find("ALPHA RECAP BODY", 1, true)
        local alpha_beta_position = expanded_text:find("ALPHA BETA RECAP BODY", 1, true)
        assert.is_not_nil(alpha_position)
        assert.is_not_nil(alpha_beta_position)
        -- sorted order: "alpha" before "alpha-beta", regardless of typed order
        assert.is_true(alpha_position < alpha_beta_position)
    end)

    it("a command embedded mid-prose is stripped from both sides", function()
        local expanded_text = recaps.expand_resume_slash_commands("before /resume_alpha after")
        assert.is_true(expanded_text:find("before", 1, true) ~= nil)
        assert.is_true(expanded_text:find("after", 1, true) ~= nil)
        assert.is_false(expanded_text:find("/resume_alpha", 1, true) ~= nil)
    end)

    it("trailing punctuation after the command still matches the recap", function()
        local expanded_text = recaps.expand_resume_slash_commands("/resume_alpha. then we continue")
        assert.is_true(expanded_text:find("ALPHA RECAP BODY", 1, true) ~= nil)
        assert.is_true(expanded_text:find("then we continue", 1, true) ~= nil)
    end)

    it("tab completion offers every shared recap as /resume_<name>", function()
        local completions = prompt_parser.SlashCommandCompletion("/resume_", "AskAgent /resume_", 17)
        -- FYI membership (not assert.are.same) b/c the list also carries the
        -- bare /resume_ hint plus every skill/static command
        for _, expected_command in ipairs({
            recaps.RESUME_PREFIX,
            "/resume_2026-12-10-window-work",
            "/resume_alpha",
            "/resume_alpha-beta",
        }) do
            assert.is_true(vim.tbl_contains(completions, expected_command), "missing " .. expected_command)
        end
    end)

    -- the hint is discoverable at the top level, but the (expensive) name scan
    -- only happens once the lead has all of "/resume_"
    it("top level completion offers the /resume_ hint but not the recap names", function()
        local completions = prompt_parser.SlashCommandCompletion("/", "AskAgent /", 10)
        assert.is_true(vim.tbl_contains(completions, recaps.RESUME_PREFIX), "missing /resume_ hint")
        assert.is_false(vim.tbl_contains(completions, "/resume_alpha"), "recap names should not be scanned here")
    end)

    it("tab completion filters by the typed lead", function()
        local completions = prompt_parser.SlashCommandCompletion("/resume_alpha-", "AskAgent /resume_alpha-", 22)
        assert.are.same({ "/resume_alpha-beta" }, completions)
    end)

    it("the initial-prompt render path inlines /resume_ like skills are injected", function()
        local includes = prompt_parser.render("/resume_alpha continue the work")
        assert.is_true(includes.rendered_prompt:find("ALPHA RECAP BODY", 1, true) ~= nil)
        assert.is_true(includes.rendered_prompt:find("continue the work", 1, true) ~= nil)
        assert.is_false(includes.rendered_prompt:find("/resume_alpha", 1, true) ~= nil)
    end)
end)
