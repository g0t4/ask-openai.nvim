require("ask-openai.helpers.test_setup").modify_package_path()
local assert = require "luassert"
local describe = require("devtools.tests.describe")

local VirtualWindow = require("ask-openai.helpers.virtual_window")

--- Unique-ish buffer name per instance so tests never collide.
local name_counter = 0

--- Small float config covering a corner of the screen.
---@return vim.api.keyset.win_config
local function default_window_config()
    return {
        relative = "editor",
        style = "minimal",
        row = 0,
        col = 0,
        width = 30,
        height = 4,
        border = { "", "", "", "", "", "", "", "" },
    }
end

--- Find a valid buffer whose name tail matches (scratch names read back as
--- absolute paths, hence the tail comparison).
---@param name_tail string
---@return integer|nil bufnr
local function find_buffer_by_name_tail(name_tail)
    for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
        local full_name = vim.api.nvim_buf_get_name(bufnr)
        local actual_tail = vim.fn.fnamemodify(full_name, ":t")
        local is_match = actual_tail == name_tail and vim.api.nvim_buf_is_valid(bufnr)
        if is_match then
            return bufnr
        end
    end
    return nil
end

describe("VirtualWindow", function()
    ---@type VirtualWindow[]
    local created_instances = {}

    --- Create a test instance (auto-destroyed in after_each).
    ---@param overrides? VirtualWindowOptions
    ---@return VirtualWindow vw
    local function make_vw(overrides)
        name_counter = name_counter + 1
        local opts = vim.tbl_extend("force", {
            name = "VirtualWindowTest" .. name_counter,
            window_config = default_window_config,
        }, overrides or {})
        local vw = VirtualWindow:new(opts)
        table.insert(created_instances, vw)
        return vw
    end

    after_each(function()
        for _, vw in ipairs(created_instances) do
            pcall(function() vw:destroy() end)
        end
        created_instances = {}
        -- belt & braces: wipe any leftover test buffers
        for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
            local name_tail = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":t")
            local is_test_buffer = name_tail:match("^VirtualWindowTest") ~= nil
                and vim.api.nvim_buf_is_valid(bufnr)
            if is_test_buffer then
                pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
            end
        end
    end)

    it("creates a listed, named buffer on new() (visible in :buffers)", function()
        local vw = make_vw()
        local bufnr = find_buffer_by_name_tail(vw:name())
        assert.is_not_nil(bufnr)
        assert.are_equal(bufnr, vw:buffer_number())
        assert.is_true(vim.bo[bufnr].buflisted)
    end)

    it("show() opens a window displaying its buffer; is_shown() agrees", function()
        local vw = make_vw()
        assert.is_false(vw:is_shown())
        vw:show()
        assert.is_true(vw:is_shown())
        local displayed_bufnr = vim.api.nvim_win_get_buf(vw:window_id())
        assert.are_equal(vw:buffer_number(), displayed_bufnr)
    end)

    it("show() is idempotent (no duplicate windows)", function()
        local vw = make_vw()
        vw:show()
        local first_win_id = vw:window_id()
        vw:show()
        assert.are_equal(first_win_id, vw:window_id())
    end)

    it("hide() closes the window but keeps the buffer and its content", function()
        local vw = make_vw()
        vw:set_lines({ "hello", "world" })
        vw:show()
        vw:hide()
        assert.is_false(vw:is_shown())
        assert.is_true(vw:is_buffer_alive())
        assert.are.same({ "hello", "world" }, vw:get_lines())
    end)

    it("hide() is idempotent", function()
        local vw = make_vw()
        vw:hide()
        vw:hide()
        assert.is_false(vw:is_shown())
    end)

    it("show() after hide() reopens the SAME buffer with content intact", function()
        local vw = make_vw()
        vw:set_lines({ "persisted" })
        vw:show()
        local bufnr_before_hide = vw:buffer_number()
        vw:hide()
        vw:show()
        assert.is_true(vw:is_shown())
        assert.are_equal(bufnr_before_hide, vw:buffer_number())
        assert.are.same({ "persisted" }, vw:get_lines())
    end)

    it("restores content into a NEW buffer after the buffer is wiped externally", function()
        local vw = make_vw()
        vw:set_lines({ "precious", "content" })
        vw:hide() -- snapshot saved here
        local wiped_bufnr = vw:buffer_number()
        vim.api.nvim_buf_delete(wiped_bufnr, { force = true })
        assert.is_false(vw:is_buffer_alive())

        vw:show() -- recreates the buffer and restores the snapshot
        assert.is_true(vw:is_shown())
        assert.is_true(vw:is_buffer_alive())
        assert.are.same({ "precious", "content" }, vw:get_lines())
    end)

    it("buffer accessors recreate a wiped buffer and restore the last snapshot", function()
        local vw = make_vw()
        vw:set_lines({ "survivor" })
        vw:snapshot() -- explicit save (:hide() would do it too)
        vim.api.nvim_buf_delete(vw:buffer_number(), { force = true })
        assert.is_false(vw:is_buffer_alive())

        -- any buffer access goes through _ensure_buffer:
        assert.are.same({ "survivor" }, vw:get_lines())
        assert.is_true(vw:is_buffer_alive())
    end)

    it("recreates an EMPTY buffer when wiped without a prior snapshot (documented loss path)", function()
        local vw = make_vw()
        vw:set_lines({ "no snapshot taken" })
        vim.api.nvim_buf_delete(vw:buffer_number(), { force = true })
        local lines_after_recreate = vw:get_lines()
        assert.are.same({ "" }, lines_after_recreate)
    end)

    it("tracks external window close (WinClosed): snapshots content, reopen restores it", function()
        local vw = make_vw()
        vw:set_lines({ "saved via winclosed" })
        vw:show()
        vim.api.nvim_win_close(vw:window_id(), true) -- :q-style external close
        vim.wait(200) -- let the WinClosed autocmd run
        assert.is_false(vw:is_shown())

        vim.api.nvim_buf_delete(vw:buffer_number(), { force = true })
        vw:show()
        assert.are.same({ "saved via winclosed" }, vw:get_lines())
    end)

    it("multiple instances show/hide independently with no cross-talk", function()
        local vw_a = make_vw()
        local vw_b = make_vw()
        vw_a:set_lines({ "aaa" })
        vw_b:set_lines({ "bbb" })
        assert.are_not_equal(vw_a:buffer_number(), vw_b:buffer_number())

        vw_a:show()
        assert.is_true(vw_a:is_shown())
        assert.is_false(vw_b:is_shown())

        vw_b:show()
        assert.is_true(vw_a:is_shown())
        assert.is_true(vw_b:is_shown())

        vw_a:hide()
        assert.is_false(vw_a:is_shown())
        assert.is_true(vw_b:is_shown())

        assert.are.same({ "aaa" }, vw_a:get_lines())
        assert.are.same({ "bbb" }, vw_b:get_lines())
    end)

    it("rejects a second live instance with the same name", function()
        local vw = make_vw()
        local taken_name = vw:name()
        local ok, err = pcall(VirtualWindow.new, VirtualWindow, {
            name = taken_name,
            window_config = default_window_config,
        })
        assert.is_false(ok)
        assert.is_true(tostring(err):match("already owns") ~= nil)
    end)

    it("destroy() wipes the buffer, clears the snapshot and frees the name", function()
        local vw = make_vw()
        vw:set_lines({ "gone forever" })
        vw:show()
        vw:destroy()
        assert.is_false(vw:is_buffer_alive())
        assert.is_nil(find_buffer_by_name_tail(vw:name()))

        -- the name is free again, with a FRESH buffer (no old content):
        local vw_recreated = make_vw({ name = vw:name() })
        assert.are.same({ "" }, vw_recreated:get_lines())
    end)

    it("adopts an orphan buffer with its name instead of raising E95", function()
        name_counter = name_counter + 1
        local orphan_name = "VirtualWindowTestOrphan" .. name_counter
        local orphan_bufnr = vim.api.nvim_create_buf(true, true)
        vim.api.nvim_buf_set_name(orphan_bufnr, orphan_name)
        vim.api.nvim_buf_set_lines(orphan_bufnr, 0, -1, false, { "orphan content" })

        local vw = make_vw({ name = orphan_name })
        assert.are_equal(orphan_bufnr, vw:buffer_number())
        assert.are.same({ "orphan content" }, vw:get_lines())
    end)

    it("is_shown() rejects a window id pointing at another buffer (id recycling guard)", function()
        local vw = make_vw()
        -- captured BEFORE show() (show enters its window, stealing focus):
        local foreign_win_id = vim.api.nvim_get_current_win()
        vw:show()
        local foreign_shows_our_buffer = vim.api.nvim_win_get_buf(foreign_win_id) == vw:buffer_number()
        assert.is_false(foreign_shows_our_buffer)

        vw._winid = foreign_win_id -- whitebox: simulate a recycled id
        assert.is_false(vw:is_shown())
    end)

    it("VimResized re-applies window_config to the shown window", function()
        local config_call_count = 0
        local counting_config = function()
            config_call_count = config_call_count + 1
            return default_window_config()
        end
        local vw = make_vw({ window_config = counting_config })
        vw:show()
        local calls_after_show = config_call_count

        vim.cmd("do VimResized")
        assert.is_true(config_call_count > calls_after_show)
        assert.is_true(vw:is_shown())
    end)

    it("fires on_show/on_hide hooks", function()
        local events = {}
        local vw = make_vw({
            on_show = function() table.insert(events, "show") end,
            on_hide = function() table.insert(events, "hide") end,
        })
        vw:show()
        vw:hide()
        assert.are.same({ "show", "hide" }, events)
    end)

    it("applies opts.winhighlight after opening (window option, not open_win key)", function()
        local vw = make_vw({ winhighlight = "NormalFloat:Visual" })
        vw:show()
        local applied_winhighlight = vim.api.nvim_get_option_value("winhighlight", { win = vw:window_id() })
        assert.are_equal("NormalFloat:Visual", applied_winhighlight)
    end)

    it("focus() makes the window current", function()
        local vw = make_vw()
        vw:show()
        vw:focus()
        assert.are_equal(vw:window_id(), vim.api.nvim_get_current_win())
    end)

    it("set/append/line_count/get operate on the buffer", function()
        local vw = make_vw()
        vw:set_lines({ "a", "b" })
        assert.are_equal(2, vw:line_count())
        vw:append_lines({ "c" })
        assert.are.same({ "a", "b", "c" }, vw:get_lines())
    end)

    it("requires name and window_config", function()
        local missing_name_ok, missing_name_err = pcall(VirtualWindow.new, VirtualWindow, {
            window_config = default_window_config,
        })
        assert.is_false(missing_name_ok)
        assert.is_true(tostring(missing_name_err):match("opts.name") ~= nil)

        local missing_config_ok, missing_config_err = pcall(VirtualWindow.new, VirtualWindow, {
            name = "VirtualWindowTestNoConfig",
        })
        assert.is_false(missing_config_ok)
        assert.is_true(tostring(missing_config_err):match("window_config") ~= nil)
    end)
end)
