---------------------------------------------------------------------------
--- A filterable list-and-select popup, a "poor man's rofi" in pure Lua.
--
-- Usage:
--
--    local pick = require("somewm").pick
--    pick.show({
--        prompt = "pass: ",
--        items = { "foo", "bar", { label = "baz", value = 42 } },
--        formatter = function(item) return item.label or item end, -- optional
--        on_select = function(item, query) ... end,
--        on_select_query = function(query) ... end,                  -- optional
--        on_cancel = function() ... end,                             -- optional
--        query = "initial text",                                     -- optional
--        custom = true,                                              -- optional
--        max_results = 15,                                           -- optional (default 15)
--        password = true,                                            -- optional
--        message = "Some explanation\nover more lines",              -- optional
--        filter = false,                                             -- optional
--        on_change = function(query, set_items) ... end,             -- optional
--        width = 600,                                                -- optional
--        screen = awful.screen.focused(),                            -- optional
--    })
--
-- Only one picker is open at a time; showing a new one closes the
-- previous one (calling its `on_cancel`).
--
-- `on_select(item, query)` is called with the selected item (as it was
-- given in `items`, not its label) and the query typed. When nothing
-- matches, Return calls `on_select_query(query)` if given, otherwise it
-- does nothing. `on_cancel` is called when the picker is dismissed
-- without a selection.
--
-- With `custom`, a non-empty query which is not exactly one of the
-- labels is offered as the first entry, so Return accepts the typed
-- text even when it is a prefix of another item; `on_select` then gets
-- the query string as the item.
--
-- With `password`, the query is shown as bullets, also in the row
-- `custom` adds, and the counter is hidden. With `max_results = 0` there is no list at all, just the
-- input line, e.g. for a password prompt using `on_select_query`.
--
-- A `message` is shown above the input line, wrapped to the width of
-- the popup.
--
-- With `filter = false`, the items are always shown as they are. The
-- `on_change` callback is called when the picker opens and after every
-- edit of the query; `set_items(items)` replaces the items, keeping the
-- query, as long as this picker is open. Together they make a live
-- view of something computed from the query (a calculator, a search).
--
-- Keys: type to filter (all space-separated words must match, case
-- insensitively), Up/Down, Tab/Shift+Tab or C-p/C-n (C-k/C-j) to move,
-- Page_Up/Page_Down to jump a page, Home/End, Return (or C-m) to
-- select, Escape/C-g/C-[/C-c to dismiss, BackSpace deletes a
-- character, C-w (C-BackSpace) a word, C-u the whole query. Mouse
-- button 1 selects a row, the wheel moves the selection.
--
-- While open, the picker holds a keygrabber and takes the keyboard
-- focus from the focused client, which gets it back on closing (unless
-- the focus moved elsewhere meanwhile, or the screen got locked). It
-- never opens while the screen is locked or while another keygrabber
-- runs, and it closes when its keygrabber is stopped by someone else
-- (e.g. the lockscreen), on `lock::activate`, and when its screen is
-- removed. Only the Lua lockscreen emits `lock::activate`: a picker
-- open when an ext-session-lock client locks the session stays open,
-- but gets no keys while locked (the compositor bypasses keygrabbers
-- then), and is still there after unlocking. If the `on_cancel` of
-- the previous picker opens another picker, that one stays open and
-- the new request is ignored. `pick.show` returns whether the picker
-- opened.
--
-- @module somewm.pick
---------------------------------------------------------------------------

--- The picker font.
-- @beautiful beautiful.pick_font
-- @tparam[opt=beautiful.font] string pick_font

--- The picker background colour.
-- @beautiful beautiful.pick_bg
-- @tparam[opt=beautiful.bg_normal] color pick_bg

--- The picker foreground colour.
-- @beautiful beautiful.pick_fg
-- @tparam[opt=beautiful.fg_normal] color pick_fg

--- The background colour of every other row (none by default).
-- @beautiful beautiful.pick_bg_alt
-- @tparam[opt=nil] color pick_bg_alt

--- The background colour of the selected row.
-- @beautiful beautiful.pick_bg_focus
-- @tparam[opt=beautiful.bg_focus] color pick_bg_focus

--- The foreground colour of the selected row.
-- @beautiful beautiful.pick_fg_focus
-- @tparam[opt=beautiful.fg_focus] color pick_fg_focus

--- The colour of the border and of the line under the input.
-- @beautiful beautiful.pick_border_color
-- @tparam[opt=beautiful.pick_fg] color pick_border_color

local awful = require("awful")
local beautiful = require("beautiful")
local gears = require("gears")
local wibox = require("wibox")
local dpi = beautiful.xresources.apply_dpi
local ok_lgi, lgi = pcall(require, "lgi")
local glib = ok_lgi and lgi and lgi.GLib or nil

local pick = {}

-- The single active instance (only one picker can grab the keyboard).
local active

local function casefold(s)
    return (glib and glib.utf8_casefold) and glib.utf8_casefold(s, -1) or s:lower()
end

local function utf8_len(s)
    local n = 0
    for i = 1, #s do
        local b = s:byte(i)
        if b < 0x80 or b >= 0xC0 then
            n = n + 1
        end
    end
    return n
end

-- Remove the last UTF-8 codepoint from the string.
local function drop_last_char(s)
    local i = #s
    if i == 0 then
        return s
    end
    while i > 1 and s:byte(i) >= 0x80 and s:byte(i) < 0xC0 do
        i = i - 1
    end
    return s:sub(1, i - 1)
end

-- Remove the last word (and the whitespace following it).
local function drop_last_word(s)
    return (s:gsub("%s*$", ""):gsub("[^%s]*$", ""))
end

local function theme(name, fallback)
    local v = beautiful["pick_" .. name]
    if v == nil then
        v = fallback
    end
    return v
end

-- Count lines after word wrapping, matching Clay's word-wrap layout.
local function count_wrapped_lines(msg, inner, measure)
    local lines = 0
    for text in (msg .. "\n"):gmatch("([^\n]*)\n") do
        if text == "" or measure(text) <= inner then
            lines = lines + 1
        else
            local cur, n = "", 0
            for w in text:gmatch("%S+") do
                if cur ~= "" and measure(cur .. " " .. w) <= inner then
                    cur = cur .. " " .. w
                else
                    if cur ~= "" then
                        n = n + 1
                    end
                    local ww = measure(w)
                    cur = ww > inner and "" or w
                    if ww > inner then
                        n = n + math.ceil(ww / inner)
                    end
                end
            end
            lines = lines + n + ((cur ~= "" or n == 0) and 1 or 0)
        end
    end
    return lines
end

-- Return the subset of entries matching the query, entries whose label
-- starts with the query first, otherwise preserving the original order.
local function filter(entries, query)
    local words = {}
    for w in casefold(query):gmatch("%S+") do
        table.insert(words, w)
    end
    if #words == 0 then
        return entries
    end

    local prefixed, others = {}, {}
    for _, e in ipairs(entries) do
        local ok = true
        for _, w in ipairs(words) do
            if not e.lower:find(w, 1, true) then
                ok = false
                break
            end
        end
        if ok then
            if e.lower:sub(1, #words[1]) == words[1] then
                table.insert(prefixed, e)
            else
                table.insert(others, e)
            end
        end
    end
    for _, e in ipairs(others) do
        table.insert(prefixed, e)
    end
    return prefixed
end

-- Whether the session is locked, by the Lua lockscreen or by an
-- ext-session-lock client.
local function locked()
    return awesome.locked or awesome.lock_mechanism ~= nil
end

--- Close the active picker (if any) without selecting anything.
-- @staticfct somewm.pick.close
function pick.close()
    if not active then
        return
    end
    local inst = active
    active = nil
    inst.closed = true
    if inst.grabber then
        inst.grabber:stop()
        inst.grabber = nil
    end
    inst.box.visible = false
    inst.box.widget = nil
    -- Give the keyboard back, unless something else took it meanwhile
    -- or the session is locked: the locker owns the keyboard then.
    local previous = inst.previous_focus
    if previous and previous.valid and client.focus == nil and not locked() then
        client.focus = previous
    end
    if inst.on_cancel then
        gears.protected_call(inst.on_cancel)
    end
end

--- Whether a picker is open.
-- @treturn boolean
-- @staticfct somewm.pick.is_open
function pick.is_open()
    return active ~= nil
end

--- Show the picker.
-- @tparam table args See the module description.
-- @treturn boolean Whether the picker opened.
-- @staticfct somewm.pick.show
function pick.show(args)
    args = args or {}
    pick.close()
    -- The `on_cancel` of the closed picker opened another one; keep it.
    if active then
        return false
    end
    -- The locker owns the keyboard while locked; never compete.
    if locked() then
        return false
    end

    local formatter = args.formatter or tostring
    local s = args.screen or awful.screen.focused()
    if not s then
        return false
    end

    local font = theme("font", beautiful.font)
    local bg = theme("bg", beautiful.bg_normal)
    local fg = theme("fg", beautiful.fg_normal)
    local bg_focus = theme("bg_focus", beautiful.bg_focus)
    local fg_focus = theme("fg_focus", beautiful.fg_focus)
    local bg_alt = theme("bg_alt", nil)
    local border_color = theme("border_color", fg)
    local max_results = math.max(0, args.max_results or 15)
    local padding, row_padding, row_spacing, line = dpi(5, s), dpi(1, s), dpi(2, s), dpi(2, s)
    local fh = beautiful.get_font_height(font)
    local border = dpi(1, s)
    local row_h = fh + 2 * row_padding
    local area = s.workarea or s.geometry

    local width = math.min(area.width, args.width or math.max(dpi(400, s), math.floor(area.width / 2)))
    local inner = math.max(1, width - 2 * padding - 2 * row_padding)

    local function measure_width(text)
        if text == "" then
            return 0
        end
        if wibox.widget.textbox.get_markup_geometry then
            return wibox.widget.textbox.get_markup_geometry(gears.string.xml_escape(text), s, font).width
        end
        return utf8_len(text) * fh / 2
    end

    -- The message, if any, wrapped; the textbox cannot tell its
    -- height for a width, so count the wrapped lines from their widths
    -- and cap them so the input line always fits inside the work area.
    local message, message_h
    if args.message and args.message ~= "" then
        local max_msg_h = math.max(0, area.height - 2 * border - 2 * padding - row_h)
        local max_msg_lines = math.max(0, math.floor((max_msg_h - 2 * row_padding - row_spacing) / fh))
        if max_msg_lines > 0 then
            local lines = math.min(max_msg_lines, count_wrapped_lines(args.message, inner, measure_width))
            message_h = lines * fh + 2 * row_padding + row_spacing
            message = wibox.widget({
                {
                    widget = wibox.widget.textbox,
                    font = font,
                    text = args.message,
                    wrap = "word_char",
                    -- A textbox ellipsizes by default, and then wraps
                    -- only at newlines.
                    ellipsize = "none",
                    forced_height = lines * fh,
                },
                left = row_padding,
                right = row_padding,
                top = row_padding,
                bottom = row_padding + row_spacing,
                widget = wibox.container.margin,
            })
        end
    end

    -- Show only as many rows as fit into the work area.
    local room = area.height - 2 * border - 2 * padding - row_h - line - (message_h or 0)
    max_results = math.min(max_results, math.max(0, math.floor(room / (row_h + row_spacing))))

    local entries
    local function set_entries(items)
        entries = {}
        for i, item in ipairs(items or {}) do
            local label = tostring(formatter(item))
            entries[i] = { item = item, label = label, lower = casefold(label) }
        end
    end
    set_entries(args.items)

    local inst = {
        query = args.query or "",
        matches = entries,
        selected = 1,
        offset = 0,
        on_cancel = args.on_cancel,
    }

    local prompt = wibox.widget({
        widget = wibox.widget.textbox,
        font = font,
        forced_height = fh,
    })
    local counter = wibox.widget({
        widget = wibox.widget.textbox,
        font = font,
        forced_height = fh,
        halign = "right",
    })

    local rows = {}
    local list = wibox.layout.fixed.vertical()
    list.spacing = row_spacing
    for i = 1, max_results do
        local text = wibox.widget({
            widget = wibox.widget.textbox,
            font = font,
            forced_height = fh,
            ellipsize = "end",
        })
        local row = wibox.widget({
            {
                text,
                left = row_padding,
                right = row_padding,
                top = row_padding,
                bottom = row_padding,
                widget = wibox.container.margin,
            },
            widget = wibox.container.background,
        })
        rows[i] = { bg = row, text = text }
        list:add(row)
        row:buttons(gears.table.join(awful.button({}, 1, function()
            local idx = inst.offset + i
            if inst.matches[idx] then
                inst.selected = idx
                inst.accept()
            end
        end)))
    end

    local function render()
        local n = #inst.matches
        if inst.selected > n then
            inst.selected = n
        end
        if inst.selected < 1 then
            inst.selected = math.min(1, n)
        end
        if inst.selected > inst.offset + max_results then
            inst.offset = inst.selected - max_results
        elseif inst.selected <= inst.offset then
            inst.offset = math.max(0, inst.selected - 1)
        end

        local shown = args.password and string.rep("•", utf8_len(inst.query)) or inst.query
        local pfx = args.prompt or "> "
        local real = (inst.matches[1] and inst.matches[1].custom) and n - 1 or n
        local count_text = (args.password or max_results == 0) and "" or string.format("%d/%d", real, #entries)
        counter.text = count_text
        local prompt_max = math.max(fh, inner - measure_width(count_text) - dpi(8, s))
        local full = pfx .. shown .. "▏"
        if measure_width(full) > prompt_max then
            -- Clay only ellipsises at the end; trim the left so the cursor stays visible.
            local starts = {}
            for i = 1, #shown do
                local b = shown:byte(i)
                if b < 0x80 or b >= 0xC0 then
                    starts[#starts + 1] = i
                end
            end
            local lo, hi = 1, #starts + 1
            while lo < hi do
                local mid = math.floor((lo + hi) / 2)
                if
                    measure_width(pfx .. "…" .. (mid <= #starts and shown:sub(starts[mid]) or "") .. "▏")
                    <= prompt_max
                then
                    hi = mid
                else
                    lo = mid + 1
                end
            end
            full = pfx .. "…" .. (lo <= #starts and shown:sub(starts[lo]) or "") .. "▏"
        end
        prompt.text = full

        for i = 1, max_results do
            local idx = inst.offset + i
            local e = inst.matches[idx]
            local r = rows[i]
            if e then
                if e.custom and args.password then
                    -- The custom row is the query itself; mask it too.
                    r.text.text = string.rep("•", utf8_len(e.label))
                else
                    r.text.text = (e.label:gsub("[\r\n]+", " "))
                end
                if idx == inst.selected then
                    r.bg.bg = bg_focus
                    r.bg.fg = fg_focus
                else
                    r.bg.bg = (idx % 2 == 0) and bg_alt or nil
                    r.bg.fg = fg
                end
            else
                -- Keep the row height constant, so the popup does not jump.
                r.text.text = " "
                r.bg.bg = nil
            end
        end
    end

    -- The query as an entry of its own, when `custom` is set and no
    -- label matches it exactly; if an exact match exists, put it first
    -- so Return still picks the typed text.
    local function with_custom(matches)
        local q = args.custom and inst.query:gsub("^%s+", ""):gsub("%s+$", "") or ""
        if q == "" then
            return matches
        end
        for i, e in ipairs(matches) do
            if e.label == q then
                if i == 1 then
                    return matches
                end
                local out = { e }
                for j, m in ipairs(matches) do
                    if j ~= i then
                        out[#out + 1] = m
                    end
                end
                return out
            end
        end
        for _, e in ipairs(entries) do
            if e.label == q then
                return matches
            end
        end
        local out = { { item = q, label = q, lower = casefold(q), custom = true } }
        for _, e in ipairs(matches) do
            out[#out + 1] = e
        end
        return out
    end

    local function refilter()
        if max_results == 0 then
            inst.matches = {}
        else
            local matches = entries
            if args.filter ~= false then
                matches = filter(entries, inst.query)
            end
            inst.matches = with_custom(matches)
        end
        inst.selected = 1
        inst.offset = 0
        render()
    end

    local change_gen = 0
    local function notify_change()
        if not args.on_change then
            return
        end
        change_gen = change_gen + 1
        local gen = change_gen
        gears.protected_call(args.on_change, inst.query, function(items)
            if inst.closed or gen ~= change_gen then
                return
            end
            set_entries(items)
            refilter()
        end)
    end

    -- The query has changed: show the matches and tell the owner.
    local function changed()
        refilter()
        notify_change()
    end

    local function move(delta)
        local n = #inst.matches
        if n == 0 then
            return
        end
        inst.selected = ((inst.selected - 1 + delta) % n) + 1
        render()
    end

    local function page(delta)
        local n = #inst.matches
        if n == 0 then
            return
        end
        inst.selected = math.max(1, math.min(n, inst.selected + delta * max_results))
        render()
    end

    function inst.accept()
        local e = inst.matches[inst.selected]
        if not e and not args.on_select_query then
            return
        end
        local query = inst.query
        -- Close first, so the keyboard is released before the callback
        -- possibly types into the focused client.
        inst.on_cancel = nil
        pick.close()
        if e and args.on_select then
            gears.protected_call(args.on_select, e.item, query)
        elseif not e and args.on_select_query then
            gears.protected_call(args.on_select_query, query)
        end
    end

    local box = wibox({
        screen = s,
        ontop = true,
        visible = false,
        type = "dialog",
        bg = bg,
        fg = fg,
        border_width = border,
        border_color = border_color,
        width = width,
        height = 1,
    })
    local column = {
        {
            {
                prompt,
                nil,
                counter,
                layout = wibox.layout.align.horizontal,
            },
            margins = row_padding,
            widget = wibox.container.margin,
        },
        layout = wibox.layout.fixed.vertical,
    }
    if max_results > 0 then
        table.insert(column, {
            {
                list,
                top = row_spacing,
                widget = wibox.container.margin,
            },
            top = line,
            color = border_color,
            widget = wibox.container.margin,
        })
    end
    if message then
        table.insert(column, 1, message)
    end
    box.widget = wibox.widget({
        column,
        margins = padding,
        widget = wibox.container.margin,
    })
    inst.box = box
    inst.screen = s

    refilter()

    -- Size the popup to its content and centre it on the screen.
    -- (There is no wibox.widget.base.fit_widget, so compute it from
    -- the font height and the fixed margins used above.)
    box.height = 2 * padding
        + row_h -- input line
        + line
        + row_spacing
        + max_results * row_h
        + math.max(0, max_results - 1) * row_spacing
    if max_results == 0 then
        box.height = 2 * padding + row_h
    end
    box.height = box.height + (message_h or 0)
    box.x = area.x + math.floor((area.width - width) / 2)
    box.y = math.max(area.y, area.y + math.floor((area.height - box.height - 2 * border) / 3))

    list:buttons(gears.table.join(
        awful.button({}, 4, function()
            move(-1)
        end),
        awful.button({}, 5, function()
            move(1)
        end)
    ))

    inst.grabber = awful.keygrabber({
        autostart = false,
        mask_modkeys = true,
        -- Stopped by someone else, e.g. the lockscreen taking the
        -- keyboard: close, so no picker stays visible without a grab.
        stop_callback = function()
            if active == inst then
                inst.grabber = nil
                pick.close()
            end
        end,
        keypressed_callback = function(_, modifiers, key)
            local mod = {}
            for _, m in ipairs(modifiers) do
                mod[m] = true
            end

            if mod.Control then
                if key == "g" or key == "bracketleft" or key == "c" then
                    pick.close()
                elseif key == "n" or key == "j" then
                    move(1)
                elseif key == "p" or key == "k" then
                    move(-1)
                elseif key == "m" then
                    inst.accept()
                elseif key == "w" or key == "BackSpace" then
                    inst.query = drop_last_word(inst.query)
                    changed()
                elseif key == "u" then
                    inst.query = ""
                    changed()
                end
                return
            end

            if mod.Mod1 or mod.Mod4 then
                return
            end

            if key == "Escape" then
                pick.close()
            elseif key == "Return" or key == "KP_Enter" then
                inst.accept()
            elseif key == "Up" or key == "ISO_Left_Tab" then
                move(-1)
            elseif key == "Down" or key == "Tab" then
                move(1)
            elseif key == "Prior" or key == "Page_Up" then
                page(-1)
            elseif key == "Next" or key == "Page_Down" then
                page(1)
            elseif key == "Home" then
                inst.selected = 1
                render()
            elseif key == "End" then
                inst.selected = #inst.matches
                render()
            elseif key == "BackSpace" then
                inst.query = drop_last_char(inst.query)
                changed()
            elseif #key >= 1 and key:byte(1) >= 0x20 and key:byte(1) ~= 0x7f and utf8_len(key) == 1 then
                -- Single printable character (possibly multi-byte UTF-8);
                -- named keys like "Shift_R" or "F5" are longer and ignored.
                inst.query = inst.query .. key
                changed()
            elseif key == "space" then
                inst.query = inst.query .. " "
                changed()
            end
        end,
    })

    -- Own the keyboard before showing anything; start() returns false
    -- (and nil on success) when another keygrabber is running.
    if inst.grabber:start() == false then
        inst.grabber = nil
        box.widget = nil
        return false
    end

    active = inst
    box.visible = true

    -- Take the keyboard focus from the client while the picker is open.
    -- Wayland clients repeat keys themselves: one that saw a key go
    -- down but, because of the grab, never sees it go up (Return typed
    -- in a terminal running gpg, whose pinentry opens this picker)
    -- repeats it endlessly. Leaving the client stops that.
    if client and client.focus then
        inst.previous_focus = client.focus
        client.focus = nil
    end

    notify_change()
    return true
end

-- Never leave a grab behind across a lock or a screen going away.
awesome.connect_signal("lock::activate", pick.close)
screen.connect_signal("removed", function(s)
    if active and active.screen == s then
        pick.close()
    end
end)

-- For the unit tests.
pick._filter = filter
pick._drop_last_char = drop_last_char
pick._drop_last_word = drop_last_word

return pick

-- vim: filetype=lua:expandtab:shiftwidth=4:tabstop=8:softtabstop=4:textwidth=80
