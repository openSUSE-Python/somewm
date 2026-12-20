-- Unit tests for somewm.launcher, with awful, gears, menubar, naughty
-- and somewm.pick stubbed out.
describe("somewm.launcher", function()
    local launcher
    local spawned, shell, notifications, pick_calls, parse_calls, delayed
    local spawn_result, tmpdir
    local saved = {}
    local stubbed = { "awful", "gears", "menubar", "naughty", "somewm.pick" }

    local function stubs()
        return {
            awful = {
                spawn = setmetatable({
                    with_shell = function(cmd)
                        table.insert(shell, cmd)
                        return 42
                    end,
                }, {
                    __call = function(_, cmd)
                        table.insert(spawned, cmd)
                        return spawn_result or 42
                    end,
                }),
            },
            gears = {
                protected_call = function(fn, ...)
                    return fn(...)
                end,
                timer = {
                    delayed_call = function(fn)
                        table.insert(delayed, fn)
                    end,
                },
                filesystem = {
                    make_parent_directories = function(path)
                        os.execute("mkdir -p '" .. path:match("^(.*)/[^/]*$") .. "'")
                    end,
                },
            },
            menubar = {
                menu_gen = { all_menu_dirs = {} },
                utils = {
                    terminal = "xterm",
                    -- Answer later, like the asynchronous parser.
                    parse_dir = function(dir, cb)
                        table.insert(parse_calls, { dir = dir, cb = cb })
                    end,
                },
            },
            naughty = {
                notification = function(args)
                    table.insert(notifications, args)
                end,
            },
            ["somewm.pick"] = {
                show = function(args)
                    table.insert(pick_calls, args)
                    return true
                end,
            },
        }
    end

    before_each(function()
        saved.awesome = _G.awesome
        local s = stubs()
        for _, name in ipairs(stubbed) do
            saved[name] = package.loaded[name]
            package.loaded[name] = s[name]
        end
        spawned, shell, notifications, pick_calls, parse_calls, delayed = {}, {}, {}, {}, {}, {}
        spawn_result = nil
        _G.awesome = { locked = false }
        package.loaded["somewm.launcher"] = nil
        launcher = require("somewm.launcher")
        tmpdir = os.tmpname()
        os.remove(tmpdir)
        launcher.history_file = tmpdir .. "/somewm/launcher-history"
    end)

    after_each(function()
        os.execute("rm -rf '" .. tmpdir .. "'")
        package.loaded["somewm.launcher"] = nil
        for _, name in ipairs(stubbed) do
            package.loaded[name] = saved[name]
        end
        _G.awesome = saved.awesome
    end)

    local function names(entries)
        local out = {}
        for i, e in ipairs(entries) do
            out[i] = e.name
        end
        return table.concat(out, ",")
    end

    local function read_history()
        local f = io.open(launcher.history_file)
        if not f then
            return nil
        end
        local text = f:read("a")
        f:close()
        return text
    end

    describe("command", function()
        it("drops file and URL codes and quotes the others", function()
            local cmd = launcher.command({
                Name = "Fire's Fox",
                Exec = "firefox %u --name %c --file %k %i 100%% %F",
                file = "/a/b.desktop",
                Icon = "fx",
            })
            assert.are.equal([[firefox  --name 'Fire'\''s Fox' --file '/a/b.desktop' --icon 'fx' 100%]], cmd)
        end)

        it("has no command without Exec", function()
            assert.is_nil(launcher.command({ Name = "x" }))
            assert.is_nil(launcher.command({ Name = "x", Exec = "  %U " }))
        end)

        it("runs Terminal=true entries in the terminal", function()
            assert.are.equal("xterm -e htop", launcher.command({ Name = "top", Exec = "htop", Terminal = true }))
            launcher.terminal = "foot"
            assert.are.equal("foot -e htop", launcher.command({ Name = "top", Exec = "htop", Terminal = true }))
        end)
    end)

    describe("merge", function()
        it("follows the precedence of desktop file IDs", function()
            local entries = launcher.merge({
                {
                    dir = "/home/applications",
                    programs = {
                        { file = "/home/applications/hidden.desktop", Name = "Hidden", Exec = "h", show = false },
                        { file = "/home/applications/editor.desktop", Name = "My Editor", Exec = "myvi" },
                        { file = "/home/applications/gone.desktop", Name = "Gone", Exec = "g", Hidden = true },
                    },
                },
                {
                    dir = "/usr/applications/",
                    programs = {
                        { file = "/usr/applications/hidden.desktop", Name = "Hidden", Exec = "h" },
                        { file = "/usr/applications/editor.desktop", Name = "Editor", Exec = "vi" },
                        { file = "/usr/applications/gone.desktop", Name = "Gone", Exec = "g" },
                        { file = "/usr/applications/kde/gone.desktop", Name = "KDE Gone", Exec = "kg" },
                    },
                },
            })
            assert.are.equal("KDE Gone,My Editor", names(entries))
            assert.are.equal("editor.desktop", entries[2].id)
            assert.are.equal("kde-gone.desktop", entries[1].id)
        end)

        it("leaves out what cannot be launched", function()
            local entries = launcher.merge({
                {
                    dir = "/usr/applications/",
                    programs = {
                        { file = "/usr/applications/link.desktop", Name = "Link", Type = "Link", Exec = "l" },
                        { file = "/usr/applications/noexec.desktop", Name = "NoExec" },
                        { file = "/usr/applications/mimeinfo.cache", Name = "Cache", Exec = "c" },
                        {
                            file = "/usr/applications/missing.desktop",
                            Name = "Missing",
                            Exec = "m",
                            TryExec = "/nonexistent/somewm-launcher-test",
                        },
                        { file = "/usr/applications/sh.desktop", Name = "Shell", Exec = "sh", TryExec = "sh" },
                    },
                },
            })
            assert.are.equal("Shell", names(entries))
        end)

        it("labels with the generic name and drops duplicates", function()
            local entries = launcher.merge({
                {
                    dir = "/usr/applications/",
                    programs = {
                        {
                            file = "/usr/applications/zz.desktop",
                            Name = "Browser",
                            GenericName = "Web Browser",
                            Exec = "firefox %u",
                        },
                        { file = "/usr/applications/same.desktop", Name = "Same", GenericName = "same", Exec = "s" },
                        { file = "/usr/applications/sub/dup.desktop", Name = "Same", Exec = "s" },
                    },
                },
            })
            assert.are.equal(2, #entries)
            assert.are.equal("Browser  Web Browser", entries[1].label)
            assert.are.equal("Same", entries[2].label)
        end)
    end)

    describe("scan", function()
        it("scans once after loading", function()
            launcher.dirs = { "/a/" }
            assert.are.equal(1, #delayed)
            delayed[1]()
            assert.are.equal(1, #parse_calls)
        end)

        it("reports to a superseded scan's callback the newer entries", function()
            launcher.dirs = { "/usr/applications/" }
            local got
            launcher.scan(function(e)
                got = e
            end)
            launcher.scan()
            parse_calls[1].cb({ { file = "/usr/applications/old.desktop", Name = "Old", Exec = "old" } })
            assert.is_nil(got)
            parse_calls[2].cb({ { file = "/usr/applications/new.desktop", Name = "New", Exec = "new" } })
            assert.are.equal("New", names(got))
        end)
    end)

    describe("show", function()
        before_each(function()
            launcher.dirs = { "/home/applications/", "/usr/applications/" }
        end)

        local function finish_scan(first, second)
            local n = #parse_calls
            parse_calls[n - 1].cb(first)
            parse_calls[n].cb(second)
        end

        local apps = {
            { file = "/usr/applications/b.desktop", Name = "Beta", Exec = "beta" },
            { file = "/usr/applications/a.desktop", Name = "Alpha", Exec = "alpha --x" },
        }

        it("opens at once and fills in the scanned entries", function()
            assert.is_true(launcher.show())
            assert.are.equal(0, #pick_calls[1].items)
            local set = {}
            pick_calls[1].on_change("", function(items)
                table.insert(set, items)
            end)
            finish_scan(nil, apps)
            assert.are.equal(1, #set)
            assert.are.equal("Alpha,Beta", names(set[1]))
            assert.are.equal("Alpha", pick_calls[1].formatter(set[1][1]))
            -- The first scan after loading is no longer needed.
            delayed[1]()
            assert.are.equal(2, #parse_calls)
        end)

        it("puts the recently started entries first", function()
            launcher.show()
            finish_scan({}, apps)
            launcher.launch(launcher.order(launcher.merge({ { dir = "/usr/applications/", programs = apps } }))[2])
            assert.are.same({ "beta" }, spawned)
            assert.are.equal("b.desktop\n", read_history())
            launcher.show()
            assert.are.equal("Beta,Alpha", names(pick_calls[2].items))
        end)

        it("does not replace unchanged entries", function()
            launcher.show()
            finish_scan({}, apps)
            launcher.show()
            local set = {}
            pick_calls[2].on_change("", function(items)
                table.insert(set, items)
            end)
            finish_scan({}, apps)
            assert.are.equal(0, #set)
        end)

        it("runs the query when nothing matches", function()
            launcher.show()
            pick_calls[1].on_select_query("  echo hi  ")
            pick_calls[1].on_select_query("   ")
            assert.are.same({ "echo hi" }, shell)
        end)
    end)

    describe("launch", function()
        it("starts in the working directory of Path", function()
            launcher.launch({ id = "p.desktop", command = "make", path = "/src/it's" })
            assert.are.same({ [[cd '/src/it'\''s' && exec make]] }, shell)
            assert.are.equal("p.desktop\n", read_history())
        end)

        it("reports a failed start and does not remember it", function()
            spawn_result = "no such file"
            launcher.launch({ id = "bad.desktop", command = "nope" })
            assert.are.equal(1, #notifications)
            assert.is_truthy(notifications[1].title:find("nope", 1, true))
            assert.is_nil(read_history())
        end)

        it("keeps the history newest first and bounded", function()
            launcher.history_size = 2
            for _, id in ipairs({ "a.desktop", "b.desktop", "a.desktop", "c.desktop" }) do
                launcher.launch({ id = id, command = "x" })
            end
            assert.are.equal("c.desktop\na.desktop\n", read_history())
        end)
    end)

    it("does nothing while the session is locked", function()
        for _, lock in ipairs({ { locked = true }, { lock_mechanism = "ext" } }) do
            _G.awesome = lock
            assert.is_false(launcher.show())
            launcher.launch({ id = "x.desktop", command = "x" })
            launcher.run("x")
        end
        assert.are.equal(0, #pick_calls)
        assert.are.equal(0, #spawned)
        assert.are.equal(0, #shell)
    end)
end)
