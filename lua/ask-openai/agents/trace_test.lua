require("ask-openai.helpers.test_setup").modify_package_path()
local AgentTrace = require("ask-openai.agents.trace")

describe("AgentTrace", function()
    it("starts without a pending compaction", function()
        local trace = AgentTrace:new({ messages = {} }, "http://localhost:1234")
        assert.is_false(trace.pending_compaction)
    end)
end)

describe("AgentTrace:compact_with_summary", function()
    ---@return AgentTrace
    local function make_trace_with_history()
        local trace = AgentTrace:new({ messages = {} }, "http://localhost:1234")
        table.insert(trace.messages, { role = "system", content = "STANDING SYSTEM INSTRUCTIONS" })
        table.insert(trace.messages, { role = "user", content = "do the thing" })
        table.insert(trace.messages, { role = "assistant", content = "working on it" })
        table.insert(trace.messages, { role = "tool", content = "tool output" })
        table.insert(trace.messages, { role = "developer", content = "STANDING DEVELOPER INSTRUCTIONS" })
        trace.pending_compaction = true
        return trace
    end

    it("keeps standing system/developer instructions and drops the rest of the history", function()
        local trace = make_trace_with_history()
        trace:compact_with_summary("THE SUMMARY")

        assert.equals(3, #trace.messages)
        assert.equals("system", trace.messages[1].role)
        assert.equals("STANDING SYSTEM INSTRUCTIONS", trace.messages[1].content)
        assert.equals("developer", trace.messages[2].role)
        assert.equals("STANDING DEVELOPER INSTRUCTIONS", trace.messages[2].content)
        assert.equals("user", trace.messages[3].role)
    end)

    it("scaffolds the summary as a user message and clears the pending flag", function()
        local trace = make_trace_with_history()
        trace:compact_with_summary("THE SUMMARY")

        local summary_message = trace.messages[3]
        assert.is_true(summary_message.content:find("THE SUMMARY", 1, true) ~= nil)
        assert.is_true(summary_message.content:find("compacted", 1, true) ~= nil)
        assert.is_false(trace.pending_compaction)
    end)

    it("works with a history that has no standing instructions", function()
        local trace = AgentTrace:new({ messages = {} }, "http://localhost:1234")
        table.insert(trace.messages, { role = "user", content = "do the thing" })
        trace:compact_with_summary("THE SUMMARY")

        assert.equals(1, #trace.messages)
        assert.equals("user", trace.messages[1].role)
        assert.is_true(trace.messages[1].content:find("THE SUMMARY", 1, true) ~= nil)
    end)
end)
