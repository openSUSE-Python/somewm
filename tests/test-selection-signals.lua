-- Test: the selection objects deliver their signals to Lua.
--
-- Every selection handler starts from a C pointer, and the objects are
-- only referenced into their own tracking tables, so pushing them through
-- the object registry used to yield nil: no signal ever reached a config.
-- This drives watcher, acquire, transfer and getter through a full
-- clipboard round trip.
--
-- It then leaves a watcher and an acquire active, so the compositor exits
-- with them still attached to the seat. Their cleanup only runs if it is
-- registered as the class collector; otherwise wlr_seat_destroy() aborts
-- on the watcher's listeners. That abort happens after the success line,
-- so only a runner that checks the compositor's exit status reports it.

local runner = require("_runner")

local PAYLOAD = "somewm selection payload"

local changes = {}
local requests = {}
local released = 0
local received, ended = nil, false
local acquire

local watcher = selection.watcher("CLIPBOARD")
watcher:connect_signal("selection_changed", function(_, has_owner)
    changes[#changes + 1] = has_owner
end)
watcher.active = true

local steps = {
    -- Owning the selection notifies the watcher.
    function()
        acquire = selection.acquire{selection = "CLIPBOARD",
                                    mime_types = {"text/plain"}}
        acquire:connect_signal("request", function(_, mime, transfer)
            requests[#requests + 1] = mime
            transfer:send{data = PAYLOAD}
        end)
        acquire:connect_signal("release", function() released = released + 1 end)
        assert(acquire.active, "acquire should own the selection")
        assert(changes[1] == true,
            "selection_changed(true) not delivered, got " .. tostring(changes[1]))
        return true
    end,

    -- A getter on our own selection goes through request → transfer →
    -- data → data_end.
    function()
        local getter = selection.getter{selection = "CLIPBOARD",
                                        target = "text/plain"}
        getter:connect_signal("data", function(_, data) received = data end)
        getter:connect_signal("data_end", function() ended = true end)
        return true
    end,

    function()
        if not ended then return end
        assert(requests[1] == "text/plain",
            "request not delivered, got " .. tostring(requests[1]))
        assert(received == PAYLOAD,
            "data not delivered, got " .. tostring(received))
        return true
    end,

    -- Releasing emits release on the acquire and notifies the watcher.
    function()
        acquire:release()
        assert(released == 1, "release delivered " .. released .. " times")
        assert(not acquire.active, "acquire still active after release")
        assert(changes[#changes] == false,
            "selection_changed(false) not delivered after release")
        return true
    end,

    -- Exit with an active watcher and acquire: their listeners must be
    -- off the seat before wlr_seat_destroy() asserts on them.
    function()
        acquire = selection.acquire{selection = "CLIPBOARD",
                                    mime_types = {"text/plain"}}
        assert(acquire.active, "second acquire should own the selection")
        assert(watcher.active, "watcher should still be active")
        return true
    end,
}

runner.run_steps(steps)
