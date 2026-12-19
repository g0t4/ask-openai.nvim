local combined = require("devtools.diff.combined")
local histogram = require("devtools.diff.histogram")

local highlights = { ["+"] = "diffAdded", ["-"] = "diffRemoved" }

--- Translate a line or word diff into Neovim virtual lines. Each logical
--- line has an implicit terminator in combined_word_diff, even the last.
return function(before, after, by_line)
    local lines = {}
    if by_line or #before == 0 or #after == 0 then
        for _, part in ipairs(histogram.diff(before, after)) do
            lines[#lines + 1] = { { part[2], highlights[part[1]] } }
        end
        return lines
    end

    local current = {}
    for _, part in ipairs(combined.combined_word_diff(table.concat(before, "\n"), table.concat(after, "\n"))) do
        local pieces = vim.split(part[2], "\n", { plain = true })
        for i, piece in ipairs(pieces) do
            if piece ~= "" then current[#current + 1] = { piece, highlights[part[1]] } end
            if i < #pieces then
                lines[#lines + 1] = current
                current = {}
            end
        end
    end
    if #current > 0 then lines[#lines + 1] = current end
    return lines
end
