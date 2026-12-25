-- Unit tests for somewm.pick, with the awful/beautiful/gears/wibox
-- libraries and the C globals stubbed out.
describe("somewm.pick", function()
    local pick, active_grabber, last_box, focused_screen, grab_busy
    local awesome_signals, screen_signals
    local saved = {}
    local stubbed = { "awful", "beautiful", "gears", "wibox" }

    local function make_widget(spec)
        local w = {}
        if type(spec) == "table" then
            for k, v in pairs(spec) do
                w[k] = v
            end
        end
        function w:buttons(b)
            self._buttons = b
        end
        function w:add(child)
            self._children = self._children or {}
            table.insert(self._children, child)
        end
        return w
    end

    local function stubs()
        local widget_mt = {
            __call = function(_, spec)
                return make_widget(spec)
            end,
        }
        return {
            awful = {
                screen = {
                    focused = function()
                        return focused_screen
                    end,
                },
                button = function(_, btn, fn)
                    return { button = btn, fn = fn }
                end,
                keygrabber = function(args)
                    local g = { args = args }
                    -- Like awful.keygrabber: false when another runs,
                    -- nil on success.
                    function g:start()
                        if grab_busy or active_grabber then
                            return false
                        end
                        self.started = true
                        active_grabber = self
                    end
                    function g:stop()
                        self.stopped = true
                        if active_grabber == self then
                            active_grabber = nil
                        end
                        if args.stop_callback then
                            args.stop_callback()
                        end
                    end
                    if args.autostart then
                        g:start()
                    end
                    return g
                end,
            },
            beautiful = {
                font = "monospace 12",
                bg_normal = "#000000",
                fg_normal = "#ffffff",
                bg_focus = "#0055aa",
                fg_focus = "#ffffff",
                xresources = {
                    apply_dpi = function(n)
                        return n
                    end,
                },
                get_font_height = function()
                    return 16
                end,
            },
            gears = {
                protected_call = function(fn, ...)
                    return fn(...)
                end,
                string = {
                    xml_escape = function(s)
                        return s
                    end,
                },
                table = {
                    join = function(...)
                        return { ... }
                    end,
                },
            },
            wibox = setmetatable({
                widget = setmetatable({ textbox = "textbox" }, widget_mt),
                container = { margin = "margin", background = "background" },
                layout = {
                    align = { horizontal = "align.horizontal" },
                    stack = "stack",
                    fixed = {
                        vertical = function()
                            return make_widget({})
                        end,
                    },
                },
            }, {
                __call = function(_, args)
                    last_box = make_widget(args)
                    return last_box
                end,
            }),
        }
    end

    before_each(function()
        saved.awesome, saved.screen, saved.client = _G.awesome, _G.screen, _G.client
        local s = stubs()
        for _, name in ipairs(stubbed) do
            saved[name] = package.loaded[name]
            package.loaded[name] = s[name]
        end
        awesome_signals, screen_signals = {}, {}
        active_grabber, last_box, grab_busy = nil, nil, false
        focused_screen = {
            geometry = { x = 0, y = 0, width = 1920, height = 1080 },
            workarea = { x = 0, y = 24, width = 1920, height = 1056 },
        }
        _G.awesome = {
            locked = false,
            connect_signal = function(name, fn)
                awesome_signals[name] = fn
            end,
        }
        _G.screen = {
            connect_signal = function(name, fn)
                screen_signals[name] = fn
            end,
        }
        _G.client = nil
        package.loaded["somewm.pick"] = nil
        pick = require("somewm.pick")
    end)

    after_each(function()
        pick.close()
        package.loaded["somewm.pick"] = nil
        for _, name in ipairs(stubbed) do
            package.loaded[name] = saved[name]
        end
        _G.awesome, _G.screen, _G.client = saved.awesome, saved.screen, saved.client
    end)

    local function entries(list)
        local out = {}
        for i, label in ipairs(list) do
            out[i] = { item = label, label = label, lower = label:lower() }
        end
        return out
    end

    local function labels(list)
        local out = {}
        for i, e in ipairs(list) do
            out[i] = e.label
        end
        return table.concat(out, ",")
    end

    local function press(key, mods)
        assert.is_not_nil(active_grabber, "no active grabber")
        active_grabber.args.keypressed_callback(active_grabber, mods or {}, key)
    end

    local function shown_rows()
        local out = {}
        local list = last_box.widget[1][2][1][1]
        for _, row in ipairs(list._children) do
            local text = row[1][1].text
            if text ~= " " then
                table.insert(out, text)
            end
        end
        return table.concat(out, ",")
    end

    -- The input line, from the stack of the text and the cursor bar,
    -- with the cursor shown as "|". The stubbed text is 8 pixels a
    -- character wide, so the offset of the bar counts the characters
    -- before it.
    local function shown_prompt(stack)
        local text, left = stack[1][1].text, stack[2].left
        assert.equals(0, left % 8)
        local chars = {}
        for ch in text:gmatch("[\1-\127\192-\255][\128-\191]*") do
            chars[#chars + 1] = ch
        end
        assert.is_true(left / 8 <= #chars, "cursor beyond " .. text)
        table.insert(chars, left / 8 + 1, "|")
        return table.concat(chars)
    end

    local function prompt_text()
        return shown_prompt(last_box.widget[1][1][1][1])
    end

    local function counter_text()
        return last_box.widget[1][1][1][3].text
    end

    describe("filter", function()
        local all

        before_each(function()
            all = entries({ "web/GitHub", "mail/hub", "bank/fio", "Žluťoučký/kůň" })
        end)

        it("keeps everything in order for an empty query", function()
            assert.equals("web/GitHub,mail/hub,bank/fio,Žluťoučký/kůň", labels(pick._filter(all, "")))
            assert.equals("web/GitHub,mail/hub,bank/fio,Žluťoučký/kůň", labels(pick._filter(all, "   ")))
        end)

        it("matches case-insensitive substrings, prefixes first", function()
            assert.equals("web/GitHub,mail/hub", labels(pick._filter(all, "HUB")))
            assert.equals("mail/hub", labels(pick._filter(all, "mail")))
            assert.equals("bank/fio,web/GitHub,mail/hub", labels(pick._filter(all, "b")))
        end)

        it("requires all words to match, in any order", function()
            assert.equals("web/GitHub", labels(pick._filter(all, "hub web")))
            assert.equals("", labels(pick._filter(all, "hub fio")))
        end)

        it("matches non-ASCII text and ignores Lua patterns", function()
            assert.equals("Žluťoučký/kůň", labels(pick._filter(all, "kůň")))
            assert.equals("", labels(pick._filter(all, "%a")))
        end)
    end)

    describe("query editing", function()
        it("moves by whole UTF-8 characters", function()
            assert.equals(0, pick._prev_char("", 0))
            assert.equals(1, pick._prev_char("ab", 2))
            assert.equals(#"ků", pick._prev_char("kůň", #"kůň"))
            assert.equals(0, pick._prev_char("ň", #"ň"))
            assert.equals(1, pick._prev_char("a€", #"a€"))
            assert.equals(0, pick._next_char("", 0))
            assert.equals(#"ků", pick._next_char("kůň", 1))
            assert.equals(#"a€", pick._next_char("a€", 1))
            assert.equals(#"a€", pick._next_char("a€", #"a€"))
        end)

        it("deletes words with trailing whitespace", function()
            assert.equals("foo ", pick._drop_last_word("foo bar"))
            assert.equals("foo ", pick._drop_last_word("foo bar  "))
            assert.equals("", pick._drop_last_word("foo"))
        end)

        it("finds word boundaries around punctuation and UTF-8", function()
            local s = "sqrt(kůň + 2)"
            assert.equals(#"sqrt(kůň + ", pick._prev_word(s, #s))
            assert.equals(#"sqrt(", pick._prev_word(s, #"sqrt(kůň + "))
            assert.equals(0, pick._prev_word(s, #"sqrt("))
            assert.equals(0, pick._prev_word(s, 0))
            assert.equals(#"sqrt", pick._next_word(s, 0))
            assert.equals(#"sqrt(kůň", pick._next_word(s, #"sqrt"))
            assert.equals(#s - 1, pick._next_word(s, #"sqrt(kůň"))
            assert.equals(#s, pick._next_word(s, #s - 1))
        end)
    end)

    describe("cursor", function()
        local typed

        before_each(function()
            typed = nil
            pick.show({
                prompt = "> ",
                items = {},
                on_select_query = function(q)
                    typed = q
                end,
            })
        end)

        local function type_text(text)
            for ch in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
                press(ch == " " and "space" or ch)
            end
        end

        it("moves by characters and inserts at the cursor", function()
            type_text("kůň")
            press("Left")
            press("Left")
            assert.equals("> k|ůň", prompt_text())
            press("x")
            press("Right")
            assert.equals("> kxů|ň", prompt_text())
            press("Right")
            press("Right")
            assert.equals("> kxůň|", prompt_text())
            press("b", { "Control" })
            press("Delete")
            assert.equals("> kxů|", prompt_text())
            press("a", { "Control" })
            press("Left")
            press("d", { "Control" })
            assert.equals("> |xů", prompt_text())
            press("f", { "Control" })
            press("BackSpace")
            press("e", { "Control" })
            press("!")
            press("Return")
            assert.equals("ů!", typed)
        end)

        it("moves and deletes by words", function()
            type_text("2 m to cm")
            press("Left", { "Control" })
            assert.equals("> 2 m to |cm", prompt_text())
            press("b", { "Mod1" })
            press("b", { "Mod1" })
            assert.equals("> 2 |m to cm", prompt_text())
            press("Right", { "Control" })
            assert.equals("> 2 m| to cm", prompt_text())
            press("d", { "Mod1" })
            assert.equals("> 2 m| cm", prompt_text())
            press("BackSpace", { "Mod1" })
            assert.equals("> 2 | cm", prompt_text())
            press("f", { "Mod1" })
            press("w", { "Control" })
            assert.equals("> 2  |", prompt_text())
            type_text("in")
            press("a", { "Control" })
            press("Right")
            press("Right")
            press("u", { "Control" })
            press("Return")
            assert.equals(" in", typed)
        end)

        it("keeps Home and End for the list and ignores other Mod1 chords", function()
            type_text("ab")
            press("Home")
            press("x", { "Mod1" })
            assert.equals("> ab|", prompt_text())
        end)
    end)

    it("selects with Return, ignoring Mod1/Mod4 chords but not Mod5", function()
        local selected, selected_query, cancelled = nil, nil, 0
        pick.show({
            prompt = "test: ",
            items = { "alpha", "beta", "gamma€" },
            on_select = function(item, query)
                selected, selected_query = item, query
            end,
            on_cancel = function()
                cancelled = cancelled + 1
            end,
        })
        assert.is_true(pick.is_open())
        assert.is_true(last_box.visible)
        press("z", { "Mod4" })
        press("z", { "Mod1" })
        press("€", { "Mod5" })
        press("Return")
        assert.is_false(pick.is_open())
        assert.equals("gamma€", selected)
        assert.equals("€", selected_query)
        assert.equals(0, cancelled)
    end)

    it("stays open on Return without matches, cancels on Escape", function()
        local selected, cancelled = nil, 0
        pick.show({
            items = { "alpha", "beta" },
            on_select = function(item)
                selected = item
            end,
            on_cancel = function()
                cancelled = cancelled + 1
            end,
        })
        press("z")
        press("Return")
        assert.is_true(pick.is_open())
        assert.is_nil(selected)
        assert.equals(0, cancelled)
        press("Escape")
        assert.is_false(pick.is_open())
        assert.equals(1, cancelled)
    end)

    it("passes the query to on_select_query when nothing matches", function()
        local custom_query
        pick.show({
            items = { "alpha" },
            on_select_query = function(q)
                custom_query = q
            end,
        })
        press("q")
        press("Return")
        assert.is_false(pick.is_open())
        assert.equals("q", custom_query)
    end)

    it("offers a custom query first unless it is exactly an item", function()
        local selected, selected_query
        pick.show({
            items = { "testing", "test", "other" },
            query = "tes",
            custom = true,
            on_select = function(item, query)
                selected, selected_query = item, query
            end,
        })
        assert.equals("tes,testing,test", shown_rows())
        assert.equals("2/3", counter_text())
        press("Return")
        assert.is_false(pick.is_open())
        assert.equals("tes", selected)
        assert.equals("tes", selected_query)

        local function pick_exact()
            pick.show({
                items = { "testing", "test" },
                query = "test",
                custom = true,
                on_select = function(item)
                    selected = item
                end,
            })
        end
        -- Exact match is put first without duplicating it, so Return picks it.
        pick_exact()
        assert.equals("test,testing", shown_rows())
        press("Return")
        assert.equals("test", selected)

        pick_exact()
        for _ = 1, 4 do
            press("BackSpace")
        end
        -- An empty query adds no custom entry.
        assert.equals("testing,test", shown_rows())
        press("Down")
        press("Return")
        assert.equals("test", selected)
    end)

    it("pages with XKB Prior and Next and never selects hidden items", function()
        local selected, custom_query
        local function on_select(i)
            selected = i
        end
        pick.show({ items = { "a", "b", "c", "d", "e" }, max_results = 2, on_select = on_select })
        press("Next")
        press("Next")
        press("Prior")
        press("Return")
        assert.equals("c", selected)

        selected = nil
        pick.show({
            items = { "hidden" },
            max_results = 0,
            query = "typed",
            on_select = on_select,
            on_select_query = function(q)
                custom_query = q
            end,
        })
        assert.equals(1, #last_box.widget[1])
        assert.equals("", counter_text())
        press("Return")
        assert.is_nil(selected)
        assert.equals("typed", custom_query)
    end)

    it("never opens while locked", function()
        _G.awesome.locked = true
        assert.is_false(pick.show({ items = { "alpha" } }))
        assert.is_false(pick.is_open())
        _G.awesome.locked = false
        _G.awesome.lock_mechanism = "ext"
        assert.is_false(pick.show({ items = { "alpha" } }))
        assert.is_false(pick.is_open())
        assert.is_nil(active_grabber)
    end)

    it("shows nothing and keeps the focus while another keygrabber runs", function()
        local term = { valid = true }
        _G.client = { focus = term }
        grab_busy = true
        assert.is_false(pick.show({ items = { "alpha" } }))
        assert.is_false(pick.is_open())
        assert.is_not_true(last_box.visible)
        assert.equals(term, client.focus)
        grab_busy = false
        assert.is_true(pick.show({ items = { "alpha" } }))
        assert.is_true(last_box.visible)
    end)

    it("closes when its keygrabber is stopped, leaving the focus to the locker", function()
        local term, cancelled = { valid = true }, 0
        _G.client = { focus = term }
        pick.show({
            items = { "alpha" },
            on_cancel = function()
                cancelled = cancelled + 1
            end,
        })
        local box = last_box
        -- The lockscreen stops the running keygrabber to take the keyboard.
        _G.awesome.locked = true
        active_grabber:stop()
        assert.is_false(pick.is_open())
        assert.is_false(box.visible)
        assert.equals(1, cancelled)
        assert.is_nil(client.focus)

        -- The same when the picker's lock::activate handler runs first.
        _G.awesome.locked = false
        pick.show({ items = { "alpha" } })
        _G.awesome.locked = true
        awesome_signals["lock::activate"]()
        assert.is_false(pick.is_open())
        assert.is_nil(active_grabber)
        assert.is_nil(client.focus)
    end)

    it("keeps a picker opened by the on_cancel of the one it replaces", function()
        local inner_box
        pick.show({
            items = { "first" },
            on_cancel = function()
                pick.show({ items = { "from on_cancel" } })
                inner_box = last_box
            end,
        })
        assert.is_false(pick.show({ items = { "second" } }))
        assert.is_true(pick.is_open())
        assert.is_true(inner_box.visible)
        assert.is_not_nil(active_grabber)
        pick.close()
        assert.is_false(pick.is_open())
        assert.is_nil(active_grabber)
    end)

    it("closes on lock::activate and on removal of its screen", function()
        local cancelled = 0
        local function on_cancel()
            cancelled = cancelled + 1
        end
        pick.show({ items = { "alpha" }, on_cancel = on_cancel })
        assert.is_true(pick.is_open())
        awesome_signals["lock::activate"]()
        assert.is_false(pick.is_open())
        assert.equals(1, cancelled)

        pick.show({ items = { "alpha" }, on_cancel = on_cancel })
        screen_signals.removed({})
        assert.is_true(pick.is_open())
        screen_signals.removed(focused_screen)
        assert.is_false(pick.is_open())
        assert.equals(2, cancelled)
    end)

    it("calls on_change and ignores stale or post-close updates", function()
        local changes, setters = {}, {}
        pick.show({
            items = { "history" },
            filter = false,
            on_change = function(query, set_items)
                table.insert(changes, query)
                setters[query] = set_items
            end,
        })
        assert.same({ "" }, changes)
        press("1")
        press("+")
        assert.equals("1+", changes[3])
        assert.equals("history", shown_rows())
        setters["1+"]({ "= 1", "history" })
        assert.equals("= 1,history", shown_rows())
        -- A late result for an earlier query must not overwrite the current one.
        setters[""]({ "old" })
        assert.equals("= 1,history", shown_rows())
        press("BackSpace")
        assert.equals("1", changes[4])
        pick.close()
        setters["1"]({ "stale" })
        assert.is_false(pick.is_open())
    end)

    it("masks the query in password mode", function()
        local typed
        pick.show({
            prompt = "pw: ",
            items = {},
            password = true,
            max_results = 0,
            on_select_query = function(query)
                typed = query
            end,
        })
        local one_line = last_box.height
        press("s")
        press("€")
        press("space")
        assert.equals("pw: •••|", prompt_text())
        assert.equals("", counter_text())
        press("Return")
        assert.is_false(pick.is_open())
        assert.equals("s€ ", typed)
        pick.show({ items = {}, max_results = 1 })
        assert.is_true(one_line < last_box.height)
    end)

    it("masks the custom row in password mode", function()
        pick.show({ items = { "other" }, password = true, custom = true, query = "s€cret" })
        assert.equals("••••••", shown_rows())
        assert.is_falsy(shown_rows():find("cret", 1, true))
    end)

    it("shows a message above the input line, making room for it", function()
        pick.show({ items = {}, max_results = 0 })
        local one_line = last_box.height
        pick.show({ items = {}, max_results = 0, password = true, message = "one\ntwo" })
        local column = last_box.widget[1]
        assert.equals("one\ntwo", column[1][1].text)
        -- Ellipsizing would make the text wrap only at newlines.
        assert.equals("none", column[1][1].ellipsize)
        assert.is_truthy(shown_prompt(column[2][1][1]):find("^> |$"))
        local two_lines = last_box.height
        assert.equals(one_line + 2 * 16 + 2 + 2, two_lines)
        pick.show({ items = {}, max_results = 0, message = string.rep("x", 400) })
        assert.is_true(last_box.height > two_lines)

        -- Word-wrapped lines are counted by words, not raw total width.
        -- inner = 100 - 10 - 2 = 88 px; 7-char words are 56 px each, so 3 words take 3 lines.
        pick.show({ items = {}, max_results = 0, width = 100, message = "aaaaaaa bbbbbbb ccccccc" })
        assert.equals(one_line + 3 * 16 + 2 + 2, last_box.height)

        -- A huge message is capped so the popup still fits into the work area.
        pick.show({ items = {}, max_results = 0, message = string.rep("line\n", 80) })
        assert.is_true(last_box.y + last_box.height + 2 <= focused_screen.workarea.y + focused_screen.workarea.height)

        -- A message leaves less room for the rows on a small screen.
        local short_screen = {
            geometry = { x = 0, y = 0, width = 320, height = 200 },
            workarea = { x = 0, y = 0, width = 320, height = 200 },
        }
        pick.show({ screen = short_screen, items = {}, max_results = 20, message = "one\ntwo" })
        assert.is_true(last_box.y + last_box.height + 2 <= 200)
    end)

    it("keeps the cursor visible on long queries and folds non-ASCII case", function()
        pick.show({ items = { "a" }, width = 120, query = string.rep("a", 30) .. "END" })
        local prompt_w, counter_w = last_box.widget[1][1][1][1], last_box.widget[1][1][1][3]
        assert.is_nil(prompt_w.ellipsize)
        assert.equals("right", counter_w.halign)
        assert.is_truthy(shown_prompt(prompt_w):find("^> …"))
        assert.is_truthy(shown_prompt(prompt_w):find("END|$"))
        -- At the start, the end is cut off instead.
        press("a", { "Control" })
        assert.is_truthy(shown_prompt(prompt_w):find("^> |aaa"))
        assert.is_truthy(shown_prompt(prompt_w):find("a…$"))
        -- In the middle, both ends are, and the cursor stays shown.
        for _ = 1, 15 do
            press("Right")
        end
        assert.is_truthy(shown_prompt(prompt_w):find("^> …a+|aa+…$"))
        -- The masked query is trimmed the same way.
        pick.show({ items = {}, width = 120, password = true, query = string.rep("s", 40) })
        press("a", { "Control" })
        local masked = shown_prompt(last_box.widget[1][1][1][1])
        assert.is_truthy(masked:find("^> |••"))
        assert.is_truthy(masked:find("••…$"))
        assert.is_falsy(masked:find("s", 1, true))
        if pcall(require, "lgi") then
            pick.show({ items = { "Žluťoučký/kůň", "other" }, query = "žlu" })
            assert.equals("Žluťoučký/kůň", shown_rows())
        end
    end)

    it("takes the keyboard focus from the client and gives it back", function()
        local term = { valid = true }
        _G.client = { focus = term }
        pick.show({ items = { "a" } })
        assert.is_nil(client.focus)
        press("Return")
        assert.equals(term, client.focus)

        pick.show({ items = { "a" } })
        press("Escape")
        assert.equals(term, client.focus)

        -- Unless the focus moved meanwhile ...
        local other = { valid = true }
        pick.show({ items = { "a" } })
        client.focus = other
        pick.close()
        assert.equals(other, client.focus)

        -- ... or the client is gone.
        client.focus = term
        pick.show({ items = { "a" } })
        term.valid = false
        pick.close()
        assert.is_nil(client.focus)
    end)

    it("fits the box into a small screen", function()
        local short_screen = {
            geometry = { x = 100, y = 0, width = 320, height = 200 },
            workarea = { x = 100, y = 24, width = 320, height = 176 },
        }
        pick.show({ screen = short_screen, items = { "one\ntwo" }, max_results = 20 })
        local area = short_screen.workarea
        assert.is_true(last_box.width <= area.width)
        assert.is_true(last_box.y >= area.y)
        -- Only the rows which fit are shown, border included.
        assert.is_true(last_box.y + last_box.height + 2 <= area.y + area.height)
        local list = last_box.widget[1][2][1][1]
        assert.is_true(#list._children < 20)
        assert.is_true(#list._children > 0)
        assert.equals(100 + (320 - last_box.width) / 2, last_box.x)
    end)

    it("is reachable through the lazy somewm namespace", function()
        package.loaded.somewm = nil
        assert.equals(pick, require("somewm").pick)
        package.loaded.somewm = nil
    end)
end)

-- vim: filetype=lua:expandtab:shiftwidth=4:tabstop=8:softtabstop=4:textwidth=80
