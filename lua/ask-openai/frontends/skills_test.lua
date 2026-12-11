-- FYI path setup must come first: requiring skills pulls in devtools.logs.logger
require("ask-openai.helpers.test_setup").modify_package_path()
local skills = require("ask-openai.frontends.skills")
local describe = require("devtools.tests.describe")

describe("clean_content", function()
    it("trims leading and trailing whitespace", function()
        local raw = "   Hello world   "
        local cleaned = skills.clean_contents(raw)
        assert.are_equal("Hello world", cleaned)
    end)

    it("removes HTML comments", function()
        local raw = "<!-- comment -->Hello"
        local cleaned = skills.clean_contents(raw)
        assert.are_equal("Hello", cleaned)
    end)

    it("removes HTML comments non‑greedily", function()
        local raw = "Hello <!-- first comment -->world random -->!"
        local cleaned = skills.clean_contents(raw)
        -- make sure the stripping doesn't go past end of current comment
        assert.are_equal("Hello world random -->!", cleaned)
    end)

    it("removes YAML front‑matter", function()
        local raw = [[---
foo: bar
---
Hello world]]
        local cleaned = skills.clean_contents(raw)
        assert.are_equal("Hello world", cleaned)
    end)

    it("removes BOTH - HTML comments and YAML front‑matter", function()
        local raw = [[---
foo: bar
---
<!-- comment -->  Hello   ]]
        local cleaned = skills.clean_contents(raw)
        assert.are_equal("Hello", cleaned)
    end)

    it("yaml frontmatter can have blank lines ahead of it", function()
        local raw = [[
---
bar: baz
---
Hello world]]
        local cleaned = skills.clean_contents(raw)
        assert.are_equal("Hello world", cleaned)
    end)

    it("yaml frontmatter is ignored when it is not the first non-blank line", function()
        local raw = [[foo
---
bar: baz
---
Hello world]]
        local cleaned = skills.clean_contents(raw)
        assert.are_equal(raw, cleaned)
    end)

    it("removes multiple HTML comments and trims", function()
        local raw = "Hello <!--c1--> world <!--c2-->"
        local cleaned = skills.clean_contents(raw)
        -- Expected: comments removed, leading/trailing whitespace trimmed, internal double space retained.
        assert.are_equal("Hello  world", cleaned)
    end)
end)

describe("strip_slash_command", function()
    it("removes a command at the start", function()
        local any_removed, cleaned = skills.strip_slash_command("/tools fix the bug", "/tools")
        assert.is_true(any_removed)
        assert.are_equal("fix the bug", cleaned)
    end)

    it("removes a command at the end", function()
        local any_removed, cleaned = skills.strip_slash_command("fix the bug /tools", "/tools")
        assert.is_true(any_removed)
        assert.are_equal("fix the bug", cleaned)
    end)

    it("removes a command in the middle, preserving the whitespace before it", function()
        local any_removed, cleaned = skills.strip_slash_command("fix  /tools  the bug", "/tools")
        assert.is_true(any_removed)
        -- FYI the replacement keeps the first capture group (the whitespace before the command),
        -- so the double space before the command is preserved (matches the original behavior)
        assert.are_equal("fix  the bug", cleaned)
    end)

    it("removes a command that is the entire text", function()
        local any_removed, cleaned = skills.strip_slash_command("/compact", "/compact")
        assert.is_true(any_removed)
        assert.are_equal("", cleaned)
    end)

    it("removes a lone command surrounded by whitespace", function()
        local any_removed, cleaned = skills.strip_slash_command("  /compact  ", "/compact")
        assert.is_true(any_removed)
        assert.are_equal("", cleaned)
    end)

    it("removes every occurrence of a duplicated command", function()
        local any_removed, cleaned = skills.strip_slash_command("/tools a /tools b", "/tools")
        assert.is_true(any_removed)
        assert.are_equal("a b", cleaned)
    end)

    it("leaves text without the command untouched", function()
        local any_removed, cleaned = skills.strip_slash_command("fix the bug", "/tools")
        assert.is_false(any_removed)
        assert.are_equal("fix the bug", cleaned)
    end)

    it("does not match a command that is only a prefix of a word", function()
        local any_removed, cleaned = skills.strip_slash_command("/toolsx the bug", "/tools")
        assert.is_false(any_removed)
        assert.are_equal("/toolsx the bug", cleaned)
    end)
end)

describe("expand_skill_slash_commands", function()
    local temp_state
    local original_paths_by_name
    local original_cached_commands
    local original_contents_by_name

    before_each(function()
        -- * stub the skill registry so tests don't depend on the real skills directories
        original_paths_by_name = skills._skill_paths_by_name
        original_cached_commands = skills.cached_skill_slash_commands
        original_contents_by_name = skills._skill_contents_by_name

        temp_state = vim.fn.tempname()
        vim.fn.mkdir(temp_state, "p")
        local fake_skill_path = temp_state .. "/fake_skill.md"
        local file = assert(io.open(fake_skill_path, "w"))
        file:write("---\ndescription: fake skill\n---\nFAKE SKILL CONTENT\n")
        file:close()

        skills._skill_paths_by_name = { fake_skill = fake_skill_path }
        skills.cached_skill_slash_commands = { "fake_skill" }
        skills._skill_contents_by_name = {}
    end)

    after_each(function()
        skills._skill_paths_by_name = original_paths_by_name
        skills.cached_skill_slash_commands = original_cached_commands
        skills._skill_contents_by_name = original_contents_by_name
        vim.fn.delete(temp_state, "rf")
    end)

    it("swaps a lone skill command for its contents", function()
        local expanded, matched_skill_names = skills.expand_skill_slash_commands("/fake_skill")
        assert.are_equal("FAKE SKILL CONTENT", expanded)
        assert.is_true(matched_skill_names["fake_skill"])
    end)

    it("keeps surrounding text and appends skill contents", function()
        local expanded = skills.expand_skill_slash_commands("/fake_skill focus on tests")
        assert.are_equal("focus on tests\nFAKE SKILL CONTENT", expanded)
    end)

    it("expands a command in the middle of text", function()
        local expanded = skills.expand_skill_slash_commands("hello /fake_skill world")
        assert.are_equal("hello world\nFAKE SKILL CONTENT", expanded)
    end)

    it("leaves text without skill commands untouched", function()
        local expanded, matched_skill_names = skills.expand_skill_slash_commands("just chatting")
        assert.are_equal("just chatting", expanded)
        assert.is_nil(next(matched_skill_names))
    end)

    it("leaves unknown commands untouched", function()
        local expanded, matched_skill_names = skills.expand_skill_slash_commands("/notaskill")
        assert.are_equal("/notaskill", expanded)
        assert.is_nil(next(matched_skill_names))
    end)
end)
