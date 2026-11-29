require('ask-openai.helpers.testing')
local describe = require("devtools.tests.describe")
local CurlRequest = require("ask-openai.backends.curl_request")
require("ask-openai.backends.curl") -- for _G.CompletionsEndpoints

describe("CurlRequest", function()
    it(":new()", function()
        local params = { body = {}, base_url = "base_url", endpoint = CompletionsEndpoints.v1_chat_completions }
        local request = CurlRequest:new(params)

        assert.equal(request.body, params.body)
        assert.equal(request.base_url, "base_url")
        assert.equal(request.endpoint, CompletionsEndpoints.v1_chat_completions)
        assert.is_nil(request.curl_accum)
    end)
end)
