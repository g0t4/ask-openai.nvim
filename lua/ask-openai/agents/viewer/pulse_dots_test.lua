local PulseDots = require("ask-openai.agents.viewer.pulse_dots")

describe("PulseDots", function()
    it("starts on the leftmost cell", function()
        local pulse = PulseDots:new({ units_per_step = 1 })
        assert.equals(0, pulse:frame())
        assert.equals("●··", pulse:render())
    end)

    it("does not move below the units_per_step threshold", function()
        local pulse = PulseDots:new({ units_per_step = 4 })
        assert.is_false(pulse:note_units(3))
        assert.equals(0, pulse:frame())
        assert.equals("●··", pulse:render())
    end)

    it("moves exactly one step when the threshold is crossed", function()
        local pulse = PulseDots:new({ units_per_step = 4 })
        assert.is_true(pulse:note_units(4))
        assert.equals(1, pulse:frame())
        assert.equals("·●·", pulse:render())
    end)

    it("carries leftover units across calls", function()
        local pulse = PulseDots:new({ units_per_step = 4 })
        assert.is_false(pulse:note_units(2)) -- accumulator: 2
        assert.is_true(pulse:note_units(2)) -- accumulator: 4 -> one step, leftover 0
        assert.equals(1, pulse:frame())
        assert.is_false(pulse:note_units(1)) -- accumulator: 1, below threshold
        assert.equals(1, pulse:frame())
    end)

    it("advances multiple steps when a large burst arrives", function()
        local pulse = PulseDots:new({ units_per_step = 4 })
        assert.is_true(pulse:note_units(10)) -- 2 steps, leftover 2
        assert.equals(2, pulse:frame())
    end)

    it("bounces back and forth across the track", function()
        local pulse = PulseDots:new({ units_per_step = 1, track_width = 3 })
        -- ping-pong sequence for width 3: 0, 1, 2, 1 then repeats
        local frames = {}
        for _ = 1, 8 do
            pulse:note_units(1)
            frames[#frames + 1] = pulse:render()
        end
        assert.same({
            "·●·", -- step 1 (position 1)
            "··●", -- step 2 (position 2)
            "·●·", -- step 3 (bounces back to position 1)
            "●··", -- step 4 (position 0)
            "·●·", -- step 5
            "··●", -- step 6
            "·●·", -- step 7
            "●··", -- step 8 (cycle repeats)
        }, frames)
    end)

    it("keeps the track width constant across frames", function()
        local pulse = PulseDots:new({ units_per_step = 1, track_width = 5 })
        for _ = 1, 20 do
            pulse:note_units(1)
            local rendered = pulse:render()
            assert.equals(5, vim.fn.strchars(rendered)) -- cell count, not display width
            assert.equals(1, select(2, rendered:gsub("●", "")))
        end
    end)

    it("honors custom active and inactive characters", function()
        local pulse = PulseDots:new({ units_per_step = 1, active_char = "*", inactive_char = "." })
        assert.equals("*..", pulse:render())
        pulse:note_units(1)
        assert.equals(".*.", pulse:render())
    end)

    it("supports a single-cell track (dot never moves)", function()
        local pulse = PulseDots:new({ units_per_step = 1, track_width = 1 })
        assert.equals("●", pulse:render())
        assert.is_true(pulse:note_units(1))
        assert.equals(0, pulse:frame())
        assert.equals("●", pulse:render())
    end)

    it("ignores zero, negative, and nil unit counts", function()
        local pulse = PulseDots:new({ units_per_step = 1 })
        assert.is_false(pulse:note_units(0))
        assert.is_false(pulse:note_units(-5))
        assert.is_false(pulse:note_units(nil))
        assert.equals(0, pulse:frame())
    end)

    it("reset returns to the initial state", function()
        local pulse = PulseDots:new({ units_per_step = 4 })
        pulse:note_units(8) -- 2 steps: position 0 -> 1 -> 2
        assert.equals("··●", pulse:render())
        pulse:reset()
        assert.equals(0, pulse:frame())
        assert.equals("●··", pulse:render())
        -- accumulator was cleared too: one unit is not enough again
        assert.is_false(pulse:note_units(1))
        assert.equals(0, pulse:frame())
    end)

    it("uses sensible defaults", function()
        local pulse = PulseDots:new()
        assert.equals(16, pulse.units_per_step) -- ~4 tokens at the common ~4 chars/token ratio
        assert.equals(3, pulse.track_width)
        assert.equals("●··", pulse:render())
    end)

    it("rejects invalid configuration", function()
        assert.has_error(function() PulseDots:new({ units_per_step = 0 }) end)
        assert.has_error(function() PulseDots:new({ track_width = 0 }) end)
    end)
end)
