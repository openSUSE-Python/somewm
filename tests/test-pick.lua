-- Integration test for somewm.pick (real XKB, Clay layout and GLib).
local runner, gears, pick, s = require("_runner"), require("gears"), require("somewm").pick, screen.primary
local clay_warnings, orig_warn = {}, gears.debug.print_warning
gears.debug.print_warning = function(msg)
    if tostring(msg):find("wibox.clay:", 1, true) then
        table.insert(clay_warnings, tostring(msg))
    end
    return orig_warn(msg)
end

local function press(name)
    assert(_keygrabber.inject(name, true))
    _keygrabber.inject(name, false)
end

local function wait_for_tree(want)
    return function(count)
        local dump = awesome._clay_tree(s)
        if dump:find(want, 1, true) then
            return true
        end
        assert(count < 45, "clay tree never showed " .. want .. "\n" .. dump)
    end
end

local selected, selected_query
local function on_select(item)
    selected = item
end
local function on_query(q)
    selected_query = q
end

runner.run_steps({
    function()
        assert(pick.show({
            prompt = "pick: ",
            message = "Choose an item from this wrapped message",
            items = { "one", "two", "three", "four", "five" },
            max_results = 2,
            on_select = on_select,
        }))
        return true
    end,
    wait_for_tree("Choose an item"),
    function()
        press("Page_Down")
        press("Page_Down")
        press("Page_Up")
        press("Return")
        assert(selected == "three", "expected 'three', got " .. tostring(selected))
        assert(not pick.is_open())

        selected = nil
        assert(pick.show({ items = { "Žluťoučký/kůň", "other" }, query = "žlu", on_select = on_select }))
        press("Return")
        assert(selected == "Žluťoučký/kůň", "Unicode casefold failed: " .. tostring(selected))

        assert(pick.show({ items = { "a" }, width = 160, query = string.rep("x", 40) .. "TAIL" }))
        return true
    end,
    wait_for_tree("TAIL"),
    function()
        selected, selected_query = nil, nil
        assert(pick.show({
            items = { "hidden" },
            max_results = 0,
            query = "secret",
            password = true,
            on_select = on_select,
            on_select_query = on_query,
        }))
        press("Return")
        assert(selected == nil and selected_query == "secret")

        -- Editing at the cursor with the XKB names of the keys.
        selected_query = nil
        assert(pick.show({ items = {}, max_results = 0, query = "aůc", on_select_query = on_query }))
        press("Left")
        press("Delete")
        press("Left")
        press("BackSpace")
        press("b")
        press("Return")
        assert(selected_query == "bc", "cursor editing failed: " .. tostring(selected_query))
        assert(#clay_warnings == 0, "unexpected Clay warnings: " .. table.concat(clay_warnings, "; "))
        return true
    end,
}, { kill_clients = false, wait_per_step = 5 })
