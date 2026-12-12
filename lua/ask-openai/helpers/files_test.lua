require("ask-openai.helpers.testing")

local files = require("ask-openai.helpers.files")
local should = require("devtools.tests.should")

describe("files.get_repo_root cache", function()
    -- FYI get_repo_root spawns `git rev-parse`; it is called on every command
    -- line keystroke (completion), so it must not spawn one every time
    local previous_getcwd
    local systemlist_call_count = 0
    local previous_systemlist

    before_each(function()
        previous_getcwd = vim.fn.getcwd
        previous_systemlist = vim.fn.systemlist
        systemlist_call_count = 0
        files.clear_repo_root_cache()
    end)

    after_each(function()
        vim.fn.getcwd = previous_getcwd
        vim.fn.systemlist = previous_systemlist
        files.clear_repo_root_cache()
    end)

    it("shells out once per cwd, not once per call", function()
        vim.fn.systemlist = function(command)
            systemlist_call_count = systemlist_call_count + 1
            return { "/tmp/fake-repo" }
        end
        vim.fn.getcwd = function()
            return "/tmp/fake-repo-parent"
        end
        -- isdirectory must pass for the resolved root
        local original_isdirectory = vim.fn.isdirectory
        vim.fn.isdirectory = function(path)
            return path == "/tmp/fake-repo" and 1 or original_isdirectory(path)
        end

        should.be_equal("/tmp/fake-repo", files.get_repo_root())
        should.be_equal("/tmp/fake-repo", files.get_repo_root())
        should.be_equal("/tmp/fake-repo", files.get_repo_root())
        should.be_equal(1, systemlist_call_count)

        vim.fn.isdirectory = original_isdirectory
    end)

    it("re-shells out for a different cwd", function()
        local repo_root_by_cwd = {
            ["/tmp/first-repo"] = "/tmp/first-repo",
            ["/tmp/second-repo"] = "/tmp/second-repo",
        }
        local current_cwd = "/tmp/first-repo"
        vim.fn.systemlist = function(command)
            systemlist_call_count = systemlist_call_count + 1
            return { repo_root_by_cwd[current_cwd] }
        end
        vim.fn.getcwd = function()
            return current_cwd
        end
        local original_isdirectory = vim.fn.isdirectory
        vim.fn.isdirectory = function(path)
            return repo_root_by_cwd[path] and 1 or original_isdirectory(path)
        end

        should.be_equal("/tmp/first-repo", files.get_repo_root())
        should.be_equal("/tmp/first-repo", files.get_repo_root())
        should.be_equal(1, systemlist_call_count)
        current_cwd = "/tmp/second-repo"
        should.be_equal("/tmp/second-repo", files.get_repo_root())
        should.be_equal(2, systemlist_call_count)

        vim.fn.isdirectory = original_isdirectory
    end)
end)
