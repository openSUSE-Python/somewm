---------------------------------------------------------------------------
--- An application launcher on `somewm.pick`, in the manner of
-- `rofi -show drun` or `wofi --show drun`.
--
-- Usage, e.g. in place of the menubar on Mod+p:
--
--    local launcher = require("somewm").launcher
--    awful.key({ modkey }, "p", function() launcher.show() end,
--              { description = "launch an application", group = "launcher" })
--
-- The applications are the desktop entries in the directories of
-- `menubar.menu_gen.all_menu_dirs` ($XDG_DATA_HOME/applications and the
-- applications directories of $XDG_DATA_DIRS, plus whatever the
-- configuration adds there). They are read asynchronously with
-- `menubar.utils.parse_dir`, without any subprocess: once shortly after
-- the module is loaded, and again on every `show`. The picker opens at
-- once with the entries of the previous scan and is updated when the new
-- one finishes, only if the entries changed, so the selection does not
-- jump.
--
-- Desktop file IDs follow the Desktop Entry Specification: the first
-- directory providing an ID wins, so an entry in
-- ~/.local/share/applications overrides, or with `Hidden` or
-- `NoDisplay` hides, the system one of the same name. Entries which are
-- not applications, have no `Exec`, or whose `TryExec` is not installed
-- are left out. The field codes of `Exec` are expanded for a launch
-- without files or URLs; `Terminal=true` entries run in
-- `menubar.utils.terminal` (or `somewm.launcher.terminal`).
--
-- The picker filters on the name and the generic name. Recently started
-- applications come first, newest first (`somewm.launcher.history_file`),
-- the rest alphabetically. When nothing matches, Return runs the query as
-- a shell command. Nothing opens or starts while the session is locked.
--
-- The picker is themed with the `beautiful.pick_*` variables of
-- `somewm.pick`.
--
-- @module somewm.launcher
---------------------------------------------------------------------------

local awful = require("awful")
local gears = require("gears")
local menubar = require("menubar")
local naughty = require("naughty")
local pick = require("somewm.pick")
local ok_lgi, lgi = pcall(require, "lgi")
local glib = ok_lgi and lgi and lgi.GLib or nil

local function state_home()
    local dir = os.getenv("XDG_STATE_HOME")
    if not dir or dir == "" then
        dir = (os.getenv("HOME") or "") .. "/.local/state"
    end
    return dir
end

local launcher = {
    --- The file remembering the recently started desktop file IDs.
    -- @tfield string history_file
    history_file = state_home() .. "/somewm/launcher-history",
    --- How many desktop file IDs are remembered.
    -- @tfield[opt=100] integer history_size
    history_size = 100,
    --- The prompt of the picker.
    -- @tfield[opt="run: "] string prompt
    prompt = "run: ",
    --- The terminal for `Terminal=true` entries (nil: `menubar.utils.terminal`).
    -- @tfield[opt=nil] string|nil terminal
    terminal = nil,
    --- The directories to scan (nil: `menubar.menu_gen.all_menu_dirs`).
    -- @tfield[opt=nil] table|nil dirs
    dirs = nil,
}

-- The entries of the last finished scan (nil before the first one).
local cache
-- Generation of the latest scan; older scans finishing late are ignored.
local scan_gen = 0
-- Callbacks waiting for the running scan.
local waiting = {}

local function locked()
    return awesome.locked or awesome.lock_mechanism ~= nil
end

local function report(title, text)
    naughty.notification({ urgency = "critical", title = title, message = text })
end

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function casefold(s)
    return (glib and glib.utf8_casefold) and glib.utf8_casefold(s, -1) or s:lower()
end

-- Quote S for sh(1).
local function shell_quote(s)
    return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function installed(try_exec)
    if not try_exec or try_exec == "" then
        return true
    end
    if not (glib and glib.find_program_in_path) then
        return true
    end
    return glib.find_program_in_path(try_exec) ~= nil
end

--- The command line of a desktop entry.
--
-- The field codes of its `Exec` key are expanded for a launch without
-- files or URLs, and a `Terminal=true` entry is run in the terminal.
-- @tparam table program A table from `menubar.utils.parse_desktop_file`.
-- @treturn string|nil The command line, nil if there is no `Exec`.
-- @staticfct somewm.launcher.command
function launcher.command(program)
    local exec = program.Exec
    if not exec or trim(exec) == "" then
        return nil
    end
    local cmd = exec:gsub("%%(.?)", function(code)
        if code == "%" then
            return "%"
        elseif code == "c" then
            return shell_quote(program.Name or "")
        elseif code == "k" then
            return program.file and shell_quote(program.file) or ""
        elseif code == "i" then
            return program.Icon and ("--icon " .. shell_quote(program.Icon)) or ""
        end
        -- %f %F %u %U, and the deprecated %d %D %n %N %v %m: nothing.
        return ""
    end)
    cmd = trim(cmd)
    if cmd == "" then
        return nil
    end
    if program.Terminal == true then
        cmd = (launcher.terminal or menubar.utils.terminal) .. " -e " .. cmd
    end
    return cmd
end

-- The desktop file ID of FILE found in DIR (which ends with a "/").
local function desktop_id(dir, file)
    if file:sub(1, #dir) ~= dir then
        return file:match("[^/]+$")
    end
    return (file:sub(#dir + 1):gsub("/", "-"))
end

local function label(entry)
    local generic = entry.generic
    if generic and generic ~= "" and casefold(generic) ~= casefold(entry.name) then
        return entry.name .. "  " .. generic
    end
    return entry.name
end

--- Merge the desktop entries parsed from several directories.
-- @tparam table per_dir A list of `{ dir = ..., programs = { ... } }`,
--   the most important directory first, `programs` as returned by
--   `menubar.utils.parse_dir`.
-- @treturn table The launcher entries, alphabetically.
-- @staticfct somewm.launcher.merge
function launcher.merge(per_dir)
    local seen_id, seen_cmd, entries = {}, {}, {}
    for _, d in ipairs(per_dir) do
        local dir = d.dir:sub(-1) == "/" and d.dir or d.dir .. "/"
        local programs = {}
        for _, p in ipairs(d.programs or {}) do
            if p.file and p.file:match("%.desktop$") then
                table.insert(programs, p)
            end
        end
        -- parse_dir reports in directory order; make it stable.
        table.sort(programs, function(a, b)
            return a.file < b.file
        end)
        for _, p in ipairs(programs) do
            local id = desktop_id(dir, p.file)
            if not seen_id[id] then
                -- Even a hidden entry shadows the same ID further on.
                seen_id[id] = true
                local cmd = launcher.command(p)
                if
                    cmd
                    and p.show ~= false
                    and p.Hidden ~= true
                    and (p.Type == nil or p.Type == "Application")
                    and installed(p.TryExec)
                then
                    local name = trim(p.Name or "")
                    local key = name .. "\0" .. cmd
                    if name ~= "" and not seen_cmd[key] then
                        seen_cmd[key] = true
                        local entry = {
                            id = id,
                            name = name,
                            generic = p.GenericName and trim(p.GenericName) or nil,
                            command = cmd,
                            path = (p.Path and p.Path ~= "") and p.Path or nil,
                        }
                        entry.label = label(entry)
                        entry.sort_key = casefold(entry.label)
                        table.insert(entries, entry)
                    end
                end
            end
        end
    end
    table.sort(entries, function(a, b)
        if a.sort_key ~= b.sort_key then
            return a.sort_key < b.sort_key
        end
        return a.id < b.id
    end)
    return entries
end

--- Read the desktop entries again.
-- @tparam[opt] function callback Called with the entries when done; if
--   another scan starts meanwhile, with the entries of that one.
-- @staticfct somewm.launcher.scan
-- @noreturn
function launcher.scan(callback)
    scan_gen = scan_gen + 1
    local gen = scan_gen
    local dirs = launcher.dirs or menubar.menu_gen.all_menu_dirs
    local per_dir, pending = {}, #dirs
    local function finished()
        if gen ~= scan_gen then
            return
        end
        cache = launcher.merge(per_dir)
        local w = waiting
        waiting = {}
        for _, cb in ipairs(w) do
            gears.protected_call(cb, cache)
        end
    end
    if callback then
        table.insert(waiting, callback)
    end
    if pending == 0 then
        finished()
        return
    end
    for i, dir in ipairs(dirs) do
        per_dir[i] = { dir = dir, programs = {} }
        menubar.utils.parse_dir(dir, function(programs)
            per_dir[i].programs = programs or {}
            pending = pending - 1
            if pending == 0 then
                finished()
            end
        end)
    end
end

-- Recently started desktop file IDs, newest first.
local function read_history()
    local ids = {}
    local f = io.open(launcher.history_file, "r")
    if not f then
        return ids
    end
    for raw in f:lines() do
        local id = trim(raw)
        if id ~= "" then
            table.insert(ids, id)
        end
    end
    f:close()
    return ids
end

local function remember(id)
    local ids = { id }
    for _, old in ipairs(read_history()) do
        if old ~= id and #ids < launcher.history_size then
            table.insert(ids, old)
        end
    end
    gears.filesystem.make_parent_directories(launcher.history_file)
    local f = io.open(launcher.history_file, "w")
    if f then
        f:write(table.concat(ids, "\n"), "\n")
        f:close()
    end
end

--- Order entries for the picker.
-- @tparam table entries Launcher entries.
-- @treturn table The recently started entries, newest first, then the
--   rest in their original order.
-- @staticfct somewm.launcher.order
function launcher.order(entries)
    local rank = {}
    for i, id in ipairs(read_history()) do
        rank[id] = rank[id] or i
    end
    local recent, rest = {}, {}
    for _, e in ipairs(entries or {}) do
        if rank[e.id] then
            table.insert(recent, e)
        else
            table.insert(rest, e)
        end
    end
    table.sort(recent, function(a, b)
        return rank[a.id] < rank[b.id]
    end)
    for _, e in ipairs(rest) do
        table.insert(recent, e)
    end
    return recent
end

-- A string identifying the ordered ITEMS, to skip needless updates.
local function signature(items)
    local parts = {}
    for i, e in ipairs(items) do
        parts[i] = e.id .. "\0" .. e.label .. "\0" .. e.command
    end
    return table.concat(parts, "\n")
end

local function spawn(command, path)
    local result
    if path then
        result = awful.spawn.with_shell("cd " .. shell_quote(path) .. " && exec " .. command)
    else
        result = awful.spawn(command)
    end
    if type(result) == "string" then
        report("Cannot start " .. command, result)
        return false
    end
    return true
end

--- Start a launcher entry and remember it.
-- @tparam table entry A launcher entry.
-- @staticfct somewm.launcher.launch
-- @noreturn
function launcher.launch(entry)
    if locked() then
        return
    end
    if spawn(entry.command, entry.path) then
        remember(entry.id)
    end
end

--- Run a shell command typed into the launcher.
-- @tparam string command The command for sh(1).
-- @staticfct somewm.launcher.run
-- @noreturn
function launcher.run(command)
    command = trim(command or "")
    if command == "" or locked() then
        return
    end
    awful.spawn.with_shell(command)
end

--- Show the launcher.
-- @treturn boolean Whether the picker opened.
-- @staticfct somewm.launcher.show
function launcher.show()
    if locked() then
        return false
    end
    local set_items
    local items = launcher.order(cache)
    local shown = signature(items)
    local opened = pick.show({
        prompt = launcher.prompt,
        items = items,
        formatter = function(entry)
            return entry.label
        end,
        on_select = launcher.launch,
        on_select_query = launcher.run,
        -- Keep the latest setter: pick ignores the stale ones.
        on_change = function(_, setter)
            set_items = setter
        end,
        on_cancel = function()
            set_items = nil
        end,
    })
    if not opened then
        return false
    end
    launcher.scan(function()
        if not set_items then
            return
        end
        -- Replacing the items resets the selection; only do it when
        -- the applications have really changed.
        local new = launcher.order(cache)
        local sig = signature(new)
        if sig ~= shown then
            shown = sig
            set_items(new)
        end
    end)
    return true
end

-- The first scan, once the configuration (which may add directories)
-- has been loaded.
gears.timer.delayed_call(function()
    if not cache then
        launcher.scan()
    end
end)

return launcher

-- vim: filetype=lua:expandtab:shiftwidth=4:tabstop=8:softtabstop=4:textwidth=80
