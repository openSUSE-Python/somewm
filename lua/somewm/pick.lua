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
-- select, Escape/C-g/C-[/C-c to dismiss. The query is edited at a
-- cursor: Left/Right (C-b/C-f) move by a character, C-Left/C-Right
-- (M-b/M-f) by a word, C-a/C-e to the start/end; BackSpace and
-- Delete (C-d) delete a character, M-BackSpace and M-d a word,
-- C-w (C-BackSpace) the whitespace-separated word, and C-u
-- everything before the cursor. Words for moving are runs of
-- letters, digits, underscores and non-ASCII characters. Mouse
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

--- The colour of the cursor in the input line.
-- @beautiful beautiful.pick_cursor_color
-- @tparam[opt=beautiful.pick_fg] color pick_cursor_color

--- The width of the cursor in the input line, in pixels.
-- @beautiful beautiful.pick_cursor_width
-- @tparam[opt=dpi(2)] number pick_cursor_width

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

-- Remove the last word (and the whitespace following it).
local function drop_last_word(s)
    return (s:gsub("%s*$", ""):gsub("[^%s]*$", ""))
end

-- Cursor positions are byte offsets: the number of bytes before the
-- cursor, always at a UTF-8 character boundary.

local function is_continuation(b)
    return b >= 0x80 and b < 0xC0
end

-- The position one character before `pos`.
local function prev_char(s, pos)
    if pos <= 0 then
        return 0
    end
    local j = pos - 1
    while j > 0 and is_continuation(s:byte(j + 1)) do
        j = j - 1
    end
    return j
end

-- The position one character after `pos`.
local function next_char(s, pos)
    if pos >= #s then
        return #s
    end
    local j = pos + 1
    while j < #s and is_continuation(s:byte(j + 1)) do
        j = j + 1
    end
    return j
end

-- Letters, digits, underscore, and any non-ASCII byte.
local function is_word_byte(b)
    return b >= 0x80 or (b >= 0x30 and b <= 0x39) or (b >= 0x41 and b <= 0x5A) or (b >= 0x61 and b <= 0x7A) or b == 0x5F
end

-- The start of the word before `pos` (like readline's M-b).
local function prev_word(s, pos)
    local j = pos
    while j > 0 and not is_word_byte(s:byte(j)) do
        j = j - 1
    end
    while j > 0 and is_word_byte(s:byte(j)) do
        j = j - 1
    end
    return j
end

-- The end of the word after `pos` (like readline's M-f).
local function next_word(s, pos)
    local j = pos
    while j < #s and not is_word_byte(s:byte(j + 1)) do
        j = j + 1
    end
    while j < #s and is_word_byte(s:byte(j + 1)) do
        j = j + 1
    end
    return j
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
    local cursor_color = theme("cursor_color", fg) or "#ffffff"
    local cursor_width = math.max(1, theme("cursor_width", nil) or dpi(2, s))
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
        cursor = #(args.query or ""),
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
    -- The cursor is a thin bar laid over the text between two
    -- characters, so that it takes no room of its own in the line;
    -- its offset from the left is set on every refresh. A margin
    -- gives its child the whole remaining box (forced_width is only a
    -- floor there), so the bar sits in a fixed layout, which sizes it
    -- to its forced width; otherwise it would cover everything after
    -- the cursor like a selection.
    local caret = wibox.widget({
        {
            {
                widget = wibox.container.background,
                bg = cursor_color,
                forced_width = cursor_width,
                forced_height = fh,
            },
            layout = wibox.layout.fixed.horizontal,
        },
        left = 0,
        widget = wibox.container.margin,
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

        local before, after = inst.query:sub(1, inst.cursor), inst.query:sub(inst.cursor + 1)
        if args.password then
            before, after = string.rep("•", utf8_len(before)), string.rep("•", utf8_len(after))
        end
        local pfx = args.prompt or "> "
        local real = (inst.matches[1] and inst.matches[1].custom) and n - 1 or n
        local count_text = (args.password or max_results == 0) and "" or string.format("%d/%d", real, #entries)
        counter.text = count_text
        local prompt_max = math.max(fh, inner - measure_width(count_text) - dpi(8, s) - cursor_width)
        local left, right = before, after
        if measure_width(pfx .. before .. after) > prompt_max then
            -- Clay only ellipsises at the end, and that could hide the
            -- cursor: trim the text before the cursor from the left as
            -- little as needed, then show as much after it as fits.
            local function starts_of(text)
                local starts = {}
                for i = 1, #text do
                    if not is_continuation(text:byte(i)) then
                        starts[#starts + 1] = i
                    end
                end
                return starts
            end
            -- The smallest k in [lo, hi] for which fits(k) holds
            -- (fits is monotonic); hi when none below it does.
            local function search(lo, hi, fits)
                while lo < hi do
                    local mid = math.floor((lo + hi) / 2)
                    if fits(mid) then
                        hi = mid
                    else
                        lo = mid + 1
                    end
                end
                return lo
            end
            -- When trimming the left, keep a little context after the
            -- cursor too: up to three characters, and "…" if more.
            local tail_mark = after
            local after_starts = starts_of(after)
            if #after_starts > 3 then
                tail_mark = after:sub(1, after_starts[4] - 1) .. "…"
            end
            if measure_width(pfx .. before .. tail_mark) > prompt_max then
                local starts = starts_of(before)
                local k = search(1, #starts + 1, function(mid)
                    local rest = mid <= #starts and before:sub(starts[mid]) or ""
                    return measure_width(pfx .. "…" .. rest .. tail_mark) <= prompt_max
                end)
                left = "…" .. (k <= #starts and before:sub(starts[k]) or "")
            end
            if measure_width(pfx .. left .. after) > prompt_max then
                -- Keep the first m characters of `after`: the most that fit.
                local starts = starts_of(after)
                local function head(m)
                    return m < #starts and after:sub(1, starts[m + 1] - 1) .. "…" or after
                end
                local m = #starts
                    - search(0, #starts, function(d)
                        return measure_width(pfx .. left .. head(#starts - d)) <= prompt_max
                    end)
                right = head(m)
            end
        end
        prompt.text = pfx .. left .. right
        caret.left = math.floor(measure_width(pfx .. left) + 0.5)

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

    -- Replace the text between byte positions `from` and `to` (the
    -- cursor among them) with `text`, leaving the cursor after it.
    local function splice(from, to, text)
        if from > to then
            from, to = to, from
        end
        if from == to and text == "" then
            return
        end
        inst.query = inst.query:sub(1, from) .. text .. inst.query:sub(to + 1)
        inst.cursor = from + #text
        changed()
    end

    local function move_cursor(pos)
        if pos ~= inst.cursor then
            inst.cursor = pos
            render()
        end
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
                {
                    -- Room for the cursor after the last character.
                    { prompt, right = cursor_width, widget = wibox.container.margin },
                    caret,
                    layout = wibox.layout.stack,
                },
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

            local q, c = inst.query, inst.cursor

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
                    splice(#drop_last_word(q:sub(1, c)), c, "")
                elseif key == "u" then
                    splice(0, c, "")
                elseif key == "a" then
                    move_cursor(0)
                elseif key == "e" then
                    move_cursor(#q)
                elseif key == "b" then
                    move_cursor(prev_char(q, c))
                elseif key == "f" then
                    move_cursor(next_char(q, c))
                elseif key == "d" then
                    splice(c, next_char(q, c), "")
                elseif key == "Left" or key == "KP_Left" then
                    move_cursor(prev_word(q, c))
                elseif key == "Right" or key == "KP_Right" then
                    move_cursor(next_word(q, c))
                end
                return
            end

            if mod.Mod1 and not mod.Mod4 then
                if key == "b" then
                    move_cursor(prev_word(q, c))
                elseif key == "f" then
                    move_cursor(next_word(q, c))
                elseif key == "d" then
                    splice(c, next_word(q, c), "")
                elseif key == "BackSpace" then
                    splice(prev_word(q, c), c, "")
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
            elseif key == "Left" or key == "KP_Left" then
                move_cursor(prev_char(q, c))
            elseif key == "Right" or key == "KP_Right" then
                move_cursor(next_char(q, c))
            elseif key == "BackSpace" then
                splice(prev_char(q, c), c, "")
            elseif key == "Delete" or key == "KP_Delete" then
                splice(c, next_char(q, c), "")
            elseif #key >= 1 and key:byte(1) >= 0x20 and key:byte(1) ~= 0x7f and utf8_len(key) == 1 then
                -- Single printable character (possibly multi-byte UTF-8);
                -- named keys like "Shift_R" or "F5" are longer and ignored.
                splice(c, c, key)
            elseif key == "space" then
                splice(c, c, " ")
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
pick._prev_char = prev_char
pick._next_char = next_char
pick._drop_last_word = drop_last_word
pick._prev_word = prev_word
pick._next_word = next_word

return pick

-- vim: filetype=lua:expandtab:shiftwidth=4:tabstop=8:softtabstop=4:textwidth=80
