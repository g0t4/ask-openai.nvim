-- Consume only complete directives at the start. Leave paths and unknown commands intact.
return function(prompt)
    local query, reranker, exclude_tests = prompt or "", "qwen", true
    while true do
        local token, rest = query:match("^%s*(%S+)%s*(.*)$")
        if token == "/test" then
            exclude_tests = false
        elseif token == "/jina" or token == "/qwen" then
            reranker = token:sub(2)
        else
            return query, reranker, exclude_tests
        end
        query = rest
    end
end
