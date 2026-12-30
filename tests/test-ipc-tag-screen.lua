-- `somewm-client tag screen` must keep awful.tag's screen and index
-- properties in sync with the native tag screen. Otherwise awful.tag's
-- index setter looks for the tag on its old screen and fails with
-- "attempt to compare number with nil".
local runner = require('_runner')
local async = require('_async')
local awful = require('awful')

local function command(args, expected)
    local argv = {'./build-test/somewm-client', 'tag'}
    for _, arg in ipairs(args) do argv[#argv + 1] = arg end
    local done, output, errors, code
    awful.spawn.easy_async(argv, function(stdout, stderr, _, exit)
        output, errors, code, done = stdout, stderr, exit, true
    end)
    for _ = 1, 500 do
        if done then break end
        async.sleep(0.002)
    end
    assert(done, 'IPC command did not finish')
    local reply = output .. errors
    assert(code == 0, reply)
    assert(not reply:lower():find('error', 1, true), reply)
    assert(output:find(expected, 1, true), reply)
end

runner.run_async(function()
    local source = awful.screen.focused()
    local target = screen.fake_add(source.geometry.x + source.geometry.width, 0, 640, 480)
    awful.screen.focus(source)

    local resident = awful.tag.add('ipc-resident', {screen = target})
    local moving = awful.tag.add('ipc-moving', {screen = source})
    local stays = awful.tag.add('ipc-stays', {screen = source})

    command({'screen', 'ipc-moving', tostring(target.index)},
        "Moved tag 'ipc-moving' to screen " .. target.index)

    assert(moving.screen == target)
    assert(awful.tag.getproperty(moving, 'screen') == target,
        "awful.tag's screen property was not updated")
    assert(target.tags[#target.tags] == moving)

    -- awful.tag's index setter must find the tag on its new screen.
    awful.tag.object.set_index(moving, 1)
    assert(target.tags[1] == moving and target.tags[2] == resident)

    -- The source screen is reindexed without the moved tag.
    for i, t in ipairs(source.tags) do
        assert(t.index == i)
        assert(t ~= moving)
    end
    assert(stays.screen == source)

    moving:delete()
    stays:delete()
    resident:delete()
    target:fake_remove()
    runner.done()
end)
