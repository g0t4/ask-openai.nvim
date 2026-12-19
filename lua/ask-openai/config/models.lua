local M = {}

-- Configuration keys select endpoints, params, and persisted reasoning settings.
--- @alias ConfigModel "gptoss" | "qwen" | "glm" | "gemma4" | "ds4" | "ds41" | "glimmer" | "inkling2"
M.GPTOSS = "gptoss"
M.QWEN = "qwen"
M.GLM = "glm"
M.GEMMA4 = "gemma4"
M.DEEPSEEK = "ds4"
M.DEEPSEEK_41 = "ds41"
M.MUSE = "glimmer"
M.INKLING2 = "inkling2"

M.CYCLE = {
    M.GPTOSS,
    M.QWEN,
    M.GEMMA4,
    M.GLM,
    M.DEEPSEEK,
    M.MUSE,
    M.INKLING2,
}

--- @type ConfigModel
M.DEFAULT_MODEL = M.GPTOSS

--- @type string
M.THINKING_ON = "on"
M.THINKING_OFF = "off"
--- @enum REASONING_ON_OFF
M.CYCLE_REASONING_ON_OFF = {
    M.THINKING_OFF,
    M.THINKING_ON,
}

--- @enum GPTOSS_REASONING_EFFORT
M.GPTOSS_REASONING_EFFORT = {
    OFF = M.THINKING_OFF,
    LOW = "low",
    MEDIUM = "medium",
    HIGH = "high"
}
M.CYCLE_GPTOSS_REASONING_EFFORT = {
    M.GPTOSS_REASONING_EFFORT.OFF,
    M.GPTOSS_REASONING_EFFORT.LOW,
    M.GPTOSS_REASONING_EFFORT.MEDIUM,
    M.GPTOSS_REASONING_EFFORT.HIGH,
}

--- @enum QWEN_REASONING_EFFORT
M.QWEN_REASONING_EFFORT = {
    OFF = M.THINKING_OFF,
    LOW = "low",
    HIGH = "high",
    XHIGH = "xhigh",
}
M.CYCLE_QWEN_REASONING_EFFORT = {
    M.QWEN_REASONING_EFFORT.OFF,
    M.QWEN_REASONING_EFFORT.LOW,
    M.QWEN_REASONING_EFFORT.HIGH,
    M.QWEN_REASONING_EFFORT.XHIGH,
}

M.DEEPSEEK_REASONING_EFFORT = {
    OFF = M.THINKING_OFF,
    LOW = "low", -- AFAICT this is the level used by default in jinja template packaged with llama.cpp
    HIGH = "high",
    MAX = "max",
    PSM = "PSM", -- native fim tokens, only applies to FIM (predictions)
    -- PRN add File vs Repo FIM?
}
---@enum DEEPSEEK_REASONING_EFFORT
M.CYCLE_DEEPSEEK_REASONING_EFFORT = {
    M.DEEPSEEK_REASONING_EFFORT.OFF,
    M.DEEPSEEK_REASONING_EFFORT.LOW,
    M.DEEPSEEK_REASONING_EFFORT.HIGH,
    M.DEEPSEEK_REASONING_EFFORT.MAX,
    M.DEEPSEEK_REASONING_EFFORT.PSM,
}

--- @enum MUSE_REASONING_EFFORT
M.MUSE_REASONING_EFFORT = {
    OFF = M.THINKING_OFF,
    LOW = "low",
    MEDIUM = "medium",
    HIGH = "high",
    XHIGH = "xhigh",
}

M.CYCLE_MUSE_REASONING_EFFORT = {
    M.MUSE_REASONING_EFFORT.OFF,
    M.MUSE_REASONING_EFFORT.LOW,
    M.MUSE_REASONING_EFFORT.MEDIUM,
    M.MUSE_REASONING_EFFORT.HIGH,
    M.MUSE_REASONING_EFFORT.XHIGH,
}

--- @enum INKLING2_REASONING_EFFORT
M.INKLING2_REASONING_EFFORT= {
    OFF = "none",
    MINIMAL = "minimal",
    LOW = "low",
    MEDIUM = "medium",
    HIGH = "high",
    XHIGH = "xhigh",
    MAX = "max",
}
M.CYCLE_INKLING2_REASONING_EFFORT = {
    M.INKLING2_REASONING_EFFORT.OFF,
    M.INKLING2_REASONING_EFFORT.MINIMAL,
    M.INKLING2_REASONING_EFFORT.LOW,
    M.INKLING2_REASONING_EFFORT.MEDIUM,
    M.INKLING2_REASONING_EFFORT.HIGH,
    M.INKLING2_REASONING_EFFORT.XHIGH,
    M.INKLING2_REASONING_EFFORT.MAX,
}

M.MODEL_AUTHOR_MAP = {
    [M.GPTOSS] = "gptoss120b<wes.mcclure+gptoss120b@gmail.com>",
    [M.QWEN] = "qwen<wes.mcclure+qwen@gmail.com>",
    [M.DEEPSEEK] = "deepseek-v4-flash<wes.mcclure+deepseek-v4-flash@gmail.com>",
    [M.DEEPSEEK_41] = "deepseek-v4.1-flash<wes.mcclure+deepseek-v4.1-flash@gmail.com>",
    [M.MUSE] = "muse-glimmer-30b-dspark<wes.mcclure+muse-glimmer-30b-dspark@gmail.com>",
    [M.INKLING2] = "inkling2-mini<wes.mcclure+inkling2-mini@gmail.com>",
}

local MODEL_PATTERNS = {
    -- FYI escape - => %- (easy to forget and will bork the pattern)
    --
    -- ALSO, order matters: more specific patterns first
    --
    -- ggml-org/Qwen3.6-35B-A3B-GGUF:Q8_0
    { pattern = "/Qwen3%.6",            abbrev = "qwen3.6" },
    -- g0t4/Qwen-AgentWorld-35B-A3B-GGUF:Q8_0
    { pattern = "/Qwen%-AgentWorld",    abbrev = "agentworld" },
    -- ggml-org/gpt-oss-120b-GGUF
    { pattern = "/gpt%-oss",            abbrev = "gptoss" },
    -- google/gemma-4-26B-A4B-it-qat-q4_0-gguf
    { pattern = "/gemma%-4",            abbrev = "gemma4" },
    -- glm-5.3-flash
    { pattern = "glm-5.3-flash",     abbrev = "glm" },
    -- ggml-org/GLM-4.7-Flash-GGUF:Q8_0
    { pattern = "/GLM%-4.7%-Flash",     abbrev = "glm" },
    -- ggml-org/DeepSeek-V4-Flash-0731-GGUF
    { pattern = "/DeepSeek%-V4-Flash", abbrev = "ds4" },
    -- vllm deepseek-v4.1-flash setup
    { pattern = "/DeepSeek%-V4.1-Flash", abbrev = "ds4.1" },
    { pattern = "/Muse%-Glimmer",       abbrev = "glimmer" },
    { pattern = "glimmer",       abbrev = "glimmer" },
    { pattern = "inkling-2-mini",    abbrev = "inkling-2-mini" }, -- TODO shorten?
}

--- Abbreviate an actual served model ID for display; never use this as a config key.
--- @param actual_model_name string|nil
--- @return string
function M.abbreviate_actual_model_name(actual_model_name)
    if not actual_model_name then
        return "MISSING_NAME"
    end

    for _, entry in ipairs(MODEL_PATTERNS) do
        if actual_model_name:match(entry.pattern) then
            return entry.abbrev
        end
    end

    return actual_model_name
end

return M
