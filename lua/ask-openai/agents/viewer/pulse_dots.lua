--- A throughput-driven bouncing dot animation (pure logic, no nvim window deps).
---
--- Instead of a timer, the dot advances only when output actually arrives from
--- the backend (see PulseDots:note_units), so the animation doubles as a
--- liveness indicator: fast streams make it bounce quickly, slow streams make
--- it crawl, and a stalled backend freezes it.
---
--- A "unit" is deliberately opaque -- callers feed it whatever rate signal
--- they have (e.g. characters of streamed text). Chars are model-independent,
--- unlike tokens, which skew across tokenizers of different sizes.
---
--- The dot bounces back and forth across a track: positions go
--- 0..track_width-1 then track_width-2..1, repeating (ping-pong).
---
--- Example (track_width=3, units_per_step=1), one render per unit:
---   "●··"  ->  "·●·"  ->  "··●"  ->  "·●·"  ->  "●··"  ...

---@class PulseDots
---@field units_per_step integer -- units that must arrive before the dot advances one step
---@field track_width integer -- number of cells in the dot track
---@field active_char string -- character rendered at the dot's current position
---@field inactive_char string -- character rendered at the other track cells
---@field sequence integer[] -- ping-pong sequence of 0-based dot positions
---@field step_index integer -- 1-based index into sequence
---@field unit_accumulator integer -- units received since the last step
local PulseDots = {}
PulseDots.__index = PulseDots

--- Default units that must arrive before the dot advances one step.
--- Tunable via options; larger = slower animation for a given arrival rate.
--- 16 chars ~= 4 tokens at the common ~4 chars/token ratio, so this bounces
--- at a brisk-but-readable ~12 steps/s on a typical 50 tok/s stream.
local DEFAULT_UNITS_PER_STEP = 16
local DEFAULT_TRACK_WIDTH = 3
local DEFAULT_ACTIVE_CHAR = "●"
local DEFAULT_INACTIVE_CHAR = "·"

---@class PulseDotsOptions
---@field units_per_step? integer
---@field track_width? integer
---@field active_char? string
---@field inactive_char? string

--- Build the ping-pong position sequence for the track:
--- 0, 1, ..., w-1, w-2, ..., 1 (the dot bounces off both ends).
---@param track_width integer
---@return integer[]
local function build_ping_pong_sequence(track_width)
    local sequence = {}
    for position = 0, track_width - 1 do
        sequence[#sequence + 1] = position
    end
    for position = track_width - 2, 1, -1 do
        sequence[#sequence + 1] = position
    end
    return sequence
end

---@param opts? PulseDotsOptions
---@return PulseDots
function PulseDots:new(opts)
    opts = opts or {}
    local self = setmetatable({}, { __index = PulseDots })
    self.units_per_step = opts.units_per_step or DEFAULT_UNITS_PER_STEP
    self.track_width = opts.track_width or DEFAULT_TRACK_WIDTH
    self.active_char = opts.active_char or DEFAULT_ACTIVE_CHAR
    self.inactive_char = opts.inactive_char or DEFAULT_INACTIVE_CHAR
    assert(self.units_per_step >= 1, "units_per_step must be >= 1")
    assert(self.track_width >= 1, "track_width must be >= 1")
    self.sequence = build_ping_pong_sequence(self.track_width)
    self.step_index = 1
    self.unit_accumulator = 0
    return self
end

--- Record units arriving from the backend. For every whole `units_per_step`
--- crossed, the dot advances one step along the ping-pong sequence. Leftover
--- units carry over to later calls.
---@param unit_count integer? -- units received (nil/0 treated as 0)
---@return boolean moved -- whether the dot advanced at least one step
function PulseDots:note_units(unit_count)
    unit_count = unit_count or 0
    if unit_count <= 0 then
        return false
    end
    self.unit_accumulator = self.unit_accumulator + unit_count
    local steps = math.floor(self.unit_accumulator / self.units_per_step)
    if steps <= 0 then
        return false
    end
    self.unit_accumulator = self.unit_accumulator - steps * self.units_per_step
    self.step_index = ((self.step_index - 1 + steps) % #self.sequence) + 1
    return true
end

--- 0-based position of the active dot on the track.
---@return integer
function PulseDots:frame()
    return self.sequence[self.step_index]
end

--- Render the current frame as a string of `track_width` cells,
--- e.g. "●··" / "·●·" / "··●".
---@return string
function PulseDots:render()
    local active_position = self:frame()
    local cells = {}
    for position = 0, self.track_width - 1 do
        cells[#cells + 1] = (position == active_position) and self.active_char or self.inactive_char
    end
    return table.concat(cells)
end

--- Return to the initial state (leftmost dot, empty accumulator).
function PulseDots:reset()
    self.step_index = 1
    self.unit_accumulator = 0
end

return PulseDots
