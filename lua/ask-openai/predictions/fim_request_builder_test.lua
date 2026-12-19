require("ask-openai.helpers.test_setup").modify_package_path()
require("ask-openai.backends.curl")
local Builder = require("ask-openai.predictions.fim_request_builder")
local models = require("ask-openai.config.models")
local config = require("ask-openai.config")
local harmony = require("ask-openai.backends.models.gptoss.fim_harmony").gptoss

describe("Muse prediction request", function()
    local originals = { config.get_predictions_model, config.get_predictions_reasoning_level,
        config.get_endpoints, harmony.get_fim_chat_messages }
    after_each(function()
        config.get_predictions_model, config.get_predictions_reasoning_level,
            config.get_endpoints, harmony.get_fim_chat_messages = unpack(originals)
    end)

    it("keeps the prepared messages and usage request when applying Muse settings", function()
        config.get_predictions_model = function() return models.MUSE end
        config.get_predictions_reasoning_level = function() return "low" end
        config.get_endpoints = function() return { [models.MUSE] = { base_url = "http://test" } } end
        harmony.get_fim_chat_messages = function()
            return { { role = "system", content = "" }, { role = "user", content = "  predict" } }
        end
        local request = Builder.fim_request({})
        assert.is_true(request.body.stream_options.include_usage)
        assert.equals("  predict", request.body.messages[2].content)
        assert.equals("low", request.body.chat_template_kwargs.reasoning_strength)
    end)
end)
