--[[
    akacross.hotkeys - the keybind runtime every mod shares. UI-free, so a mod
    whose menu is an optional group (snipertoys, sensitivity, gamesettings,
    autologin, scriptHelper) keeps working binds without mimgui.

    A bind is data, autobind's shape, which every mod here uses:

        Keybinds.GearUp = {Toggle = new.bool(true),
                           Keys = {VK_MENU, VK_G},
                           Types = {'KeyDown', 'KeyPressed'}}

    Keys is the chord in press order; Types is per key: 'KeyDown' for the
    modifiers that must be held and the trigger type for the last one.

    THE SET (0.2.0) - the KEY half of an entry, once

    Every mod with binds carried the same lines around them, and they had
    drifted: two spellings of the same calls (hotkeysM.* and the keybindsM.*
    re-exports), three "nothing bound" repairs (one re-saved an unbound Menu on
    every start), four poll gates, capture routed before Escape in one mod and
    after it in the rest, and a cancel by hand at every tab change, close,
    reset and terminate. Now an entry declares its binds, rows and actions and
    this does the rest the same way everywhere:

        Keybinds = {..., Menu = {Toggle = new.bool(true), Keys = {}, Types = {}}}
        local bindSet = hotkeysM.set{binds = Keybinds, rows = KEYBIND_ROWS,
                                     menu = Windows.states.Settings, log = log}
        cfg:register('keybinds', Keybinds, {clear = hotkeysM.clearSaved,
                                             schema = {version = 1}})
        cfg:load()
        bindSet:repair(cfg, 'keybinds')        -- after load
        bindSet:poll(keyFunctions[, allow])    -- every tick of main()
        if bindSet:message(msg, wparam) then return end   -- onWindowMessage, first
        bindSet:render()                       -- the Keybinds (or Interface) tab
        bindSet:reset()                        -- after cfg:reset()

    `set` must run BEFORE cfg:load(): it snapshots the shipped chords, which a
    config's clear hook has emptied by the time cjc records its own defaults.
    `menu` is KEY-3: the set adds a `Menu` bind when the table has none -
    unbound - plus its editor row; its action toggles `menu` (a bool[1]), calls
    it (a function), or is the mod's own `actions.Menu` (`menu = true`, for an
    action defined after the set).
]]
local M = { _VERSION = '0.2.2' }  -- 0.2.2: nothing fires while a just-bound chord's keys are still down; 0.2.1: the poller tests each chord's trigger first, alone, and does nothing else on a frame none passes
-- Lines go to the script's logger (akacross.log: moonloader.log for warnings
-- and errors, logs\akacross.log for info and above); plain print without it.
local L do
    local ok, logM = pcall(require, 'akacross.log')
    L = (ok and type(logM) == 'table' and logM.scope) and logM.scope('hotkeys') or setmetatable({}, {
        __index = function() return function(fmt, ...)
            print('[hotkeys] ' .. (select('#', ...) > 0 and tostring(fmt):format(...) or tostring(fmt)))
        end end})
end


local PRESS_GLOBALS = {
    KeyDown = 'isKeyDown',
    KeyJustPressed = 'isKeyJustPressed',
    KeyPressed = 'wasKeyPressed',
    KeyReleased = 'wasKeyReleased',
}

-- Match one chord. A supplied press table is useful to hosts/tests; in game,
-- the MoonLoader natives are resolved lazily so this module can load anywhere.
function M.match(bind, presses)
    if not bind or not bind.Types or not bind.Keys or #bind.Keys == 0 then
        return false
    end
    for i = 1, #bind.Keys do
        local kind = bind.Types[i]
        local press = presses and presses[kind] or _G[PRESS_GLOBALS[kind]]
        if type(press) ~= 'function' or not press(bind.Keys[i]) then return false end
    end
    return true
end

function M.captureDefaults(binds)
    local out = {}
    for name, bind in pairs(binds) do
        if type(bind) == 'table' and bind.Keys and bind.Types then
            local keys, types = {}, {}
            for i, value in ipairs(bind.Keys) do keys[i] = value end
            for i, value in ipairs(bind.Types) do types[i] = value end
            out[name] = {Keys = keys, Types = types}
        end
    end
    return out
end

function M.restoreDefaults(binds, defaults)
    for name, default in pairs(defaults) do
        local bind = binds[name]
        if bind then
            bind.Keys, bind.Types = {}, {}
            for i, value in ipairs(default.Keys) do bind.Keys[i] = value end
            for i, value in ipairs(default.Types) do bind.Types[i] = value end
        end
    end
end

function M.noneBound(binds)
    for _, bind in pairs(binds) do
        if type(bind) == 'table' and bind.Keys and #bind.Keys > 0 then return false end
    end
    return true
end

-- Config clear hook: replace only chords actually present in the saved file.
-- A newly-added bind absent from an older config keeps its shipped default.
function M.clearSaved(binds, raw)
    for name, bind in pairs(binds) do
        if type(bind) == 'table' and raw:find('"' .. name .. '"', 1, true) then
            bind.Keys, bind.Types = {}, {}
        end
    end
end

--[[
    Longest chord first, with shared debounce and protected action dispatch.

    0.2.0: a chord that FIRES claims its trigger key for the rest of the pass,
    so ALT+V no longer also fires a bind on V. autobind did this for its locker
    kits only (it stopped the pass after one fired); every mod has the same
    problem the moment two binds share a last key, and the longer chord - the
    more deliberate press - is the one the player meant.
]]
function M.poller(binds, actions, opts)
    opts = opts or {}
    local lastFired, order, known = {}, {}, {}
    local function isBind(v) return type(v) == 'table' and v.Toggle and v.Keys and v.Types end
    -- Binds may come and go at runtime (autobind adds a locker kit's bind when
    -- a kit is added): one pass per tick keeps the list in step, allocating
    -- only when something changed.
    local function sync()
        for name, bind in pairs(binds) do
            if not known[name] and isBind(bind) then known[name] = true; order[#order + 1] = name end
        end
        for i = #order, 1, -1 do
            if not isBind(binds[order[i]]) then known[order[i]] = nil; table.remove(order, i) end
        end
    end
    sync()
    local function longer(a, b) return #binds[a].Keys > #binds[b].Keys end
    local debounce = opts.debounce or 0.1
    local clock = opts.clock or os.clock
    local match = opts.match or function(bind)
        if type(keycheck) == 'function' then return keycheck(bind) end
        return M.match(bind)
    end
    local report = opts.report or function(name, err)
        L.error('%s: %s', name, tostring(err))
    end

    --[[
        The trigger first. A chord matches only on a frame its last key passes
        its own press type, and nearly every frame nothing is pressed - yet the
        gate (chat, dialog and console natives), the resync, the sort and every
        full match ran for every mod every frame (/perf: fastmap's key step was
        the biggest in its loop). One native per bind decides whether any of
        that is needed. A test's own `match` has no natives to test: it always
        goes the full way.
    ]]
    local pressFns = {}
    local trigger = opts.trigger or (opts.match and function() return true end) or function(bind)
        local n = #bind.Keys
        local kind = bind.Types[n]
        local press = pressFns[kind]
        if press == nil then
            press = _G[PRESS_GLOBALS[kind] or ''] or false
            if type(press) == 'function' then pressFns[kind] = press end
        end
        return press and press(bind.Keys[n]) and true or false
    end
    local nextSync = 0

    return function()
        local now = clock()
        -- binds added or removed at runtime are picked up within half a second
        -- even while nothing is pressed
        if now >= nextSync or now < nextSync - 1 then sync(); nextSync = now + 0.5 end
        local any = false
        for i = 1, #order do
            local bind = binds[order[i]]
            if isBind(bind) and bind.Toggle[0] and #bind.Keys > 0 and #bind.Types > 0 and trigger(bind) then
                any = true
                break
            end
        end
        if not any then return end
        if opts.allow and not opts.allow() then return end
        sync()
        table.sort(order, longer) -- rebinds may change chord lengths
        local claimed = nil
        for _, name in ipairs(order) do
            local bind = binds[name]
            local trigger = bind.Keys[#bind.Keys]
            if bind.Toggle[0] and #bind.Keys > 0 and #bind.Types > 0
               and not (claimed and claimed[trigger]) and match(bind) then
                local action = actions[name]
                if action then
                    if not lastFired[name] or (now - lastFired[name]) >= debounce then
                        local ok, err = pcall(action)
                        if not ok then report(name, err) end
                        lastFired[name] = now
                    end
                    claimed = claimed or {}
                    claimed[trigger] = true
                end
            end
        end
    end
end

--[=[
    chordFromRaw(raw, name) -> {Keys, Types, enabled} | nil

    A bind as a config file saved it, read from the RAW text: for a migration
    that renames or moves a bind (akacross.config hands each step the raw
    file), since cjc only fills keys the table already has and a renamed one
    never loads. cjc tags every value (["number",18], ["string","KeyDown"],
    ["cdata","bool [1]",[true]]); a plain array or boolean reads the same.
    `enabled` comes from a Toggle or an `enabled` field, nil when neither.
]=]
function M.chordFromRaw(raw, name)
    local obj = type(raw) == 'string' and raw:match('"' .. name .. '"%s*:%s*(%b{})')
    if not obj then return nil end
    local keys, types = {}, {}
    for n in (obj:match('"Keys"%s*:%s*(%b[])') or ''):gmatch('%-?%d+') do keys[#keys + 1] = tonumber(n) end
    for w in (obj:match('"Types"%s*:%s*(%b[])') or ''):gmatch('"(%a+)"') do
        if w ~= 'string' then types[#types + 1] = w end
    end
    local flag = obj:match('"Toggle"%s*:%s*(%b[])') or obj:match('"enabled"%s*:%s*(%b[])')
        or obj:match('"enabled"%s*:%s*(%a+)')
    local enabled = nil
    if flag then enabled = flag:find('true', 1, true) ~= nil end
    return {Keys = keys, Types = types, enabled = enabled}
end

-- ------------------------------------------------------------------ the set

-- The five guards every mod polled behind, read off the natives directly so a
-- mod without akacross.functions gets them too. A native this build lacks
-- (isSampfuncsConsoleActive without SAMPFUNCS) counts as "not in the way".
local function busy(name)
    local f = _G[name]
    if type(f) ~= 'function' then return false end
    local ok, v = pcall(f)
    return ok and v and true or false
end
local function inputFree(scoreboard)
    return not busy('sampIsChatInputActive') and not busy('sampIsDialogActive')
        and not (scoreboard and busy('sampIsScoreboardOpen'))
        and not busy('isSampfuncsConsoleActive') and not busy('isPauseMenuActive')
end

-- A focused ImGui text field in any mod drawn through akacross.window: the Z
-- typed into a field is not a zoom (fastmap's rule, every mod's now).
local function typing()
    local w = package.loaded['akacross.window']
    if type(w) ~= 'table' or type(w.textInputActive) ~= 'function' then return false end
    local ok, active = pcall(w.textInputActive)
    return ok and active and true or false
end

-- The editors that can hold a capture in this Lua state, if they are loaded.
-- Read from package.loaded rather than required: this module stays UI-free.
local function capturing()
    local kb = package.loaded['akacross.keybinds']
    if type(kb) == 'table' and kb.isCapturing and kb.isCapturing() then return true end
    -- the chord just bound, until its keys are released: its own press is not one
    if type(kb) == 'table' and kb.isSettling and kb.isSettling() then return true end
    local cu = package.loaded['akacross.controls_ui']
    if type(cu) == 'table' and cu.isCapturing and cu.isCapturing() then return true end
    return false
end

local Set = {}
Set.__index = Set

local MENU_ROW = {key = 'Menu', label = 'Open menu', trigger = 'KeyPressed',
                  desc = 'Opens and closes this mod\'s settings window.'}

--- set{binds, rows, extras, menu, allow, guards, debounce, log} -> the mod's
--- bind set. `guards = false` drops the five input guards (the binds check
--- chat/dialog/console themselves); an armed rebind and a focused text field
--- still stop the poll.
--- Call before cfg:load().
function M.set(o)
    assert(type(o) == 'table' and type(o.binds) == 'table', 'akacross.hotkeys.set: binds required')
    local s = setmetatable({binds = o.binds, rows = o.rows or {}, extras = o.extras, o = o, acts = nil}, Set)
    if o.menu ~= nil then
        if o.binds.Menu == nil then
            local ok, ffi = pcall(require, 'ffi')
            local toggle = ok and ffi.new('bool[1]', true) or {[0] = true}
            o.binds.Menu = {Toggle = toggle, Keys = {}, Types = {}}
        end
        local has = false
        for _, row in ipairs(s.rows) do if row.key == 'Menu' then has = true end end
        if not has then
            local rows = {MENU_ROW}
            for i, row in ipairs(s.rows) do rows[i + 1] = row end
            s.rows = rows
        end
    end
    s.defaults = M.captureDefaults(o.binds)
    -- actions are read at fire time: poll(actions) may hand a table that is
    -- only built later in the entry than the set itself
    local actions = setmetatable({}, {__index = function(_, name)
        if name == 'Menu' and o.menu ~= nil and o.menu ~= true then
            return function()
                if type(o.menu) == 'function' then o.menu() else o.menu[0] = not o.menu[0] end
            end
        end
        return s.acts and s.acts[name]
    end})
    local log = o.log
    s.pollFn = M.poller(o.binds, actions, {
        debounce = o.debounce,
        allow = function()
            if capturing() or typing() then return false end
            -- guards = false: the binds decide themselves (keybinds' per-bind
            -- allow = {chat, dialog, console})
            if o.guards ~= false and not inputFree(true) then return false end
            local allow = s.allowFn or o.allow
            return not allow or allow() and true or false
        end,
        report = function(name, err)
            if log and log.error then log.error('bind %s error: %s', name, tostring(err))
            else L.error('%s: %s', name, tostring(err)) end
        end,
    })
    return s
end

--- Every tick of main(): fire what is pressed. `actions` is name -> function;
--- `allow` is the mod's own extra gate (a claim, a state), for one that closes
--- over locals defined after the set. Both are read every tick.
function Set:poll(actions, allow)
    if actions then self.acts = actions end
    if allow then self.allowFn = allow end
    self.pollFn()
end

--- After cfg:load(): a file in which EVERY bind is empty is not something a
--- player does by hand (it is what an early build's clear hook wrote), so the
--- shipped chords go back. A set whose shipped chords are all unbound has
--- nothing to restore and is left alone.
function Set:repair(cfg, file)
    if not M.noneBound(self.binds) or M.noneBound(self.defaults) then return false end
    M.restoreDefaults(self.binds, self.defaults)
    if cfg and cfg.save then pcall(cfg.save, cfg, file) end
    local log = self.o.log
    if log and log.warn then log.warn('every keybind was empty; restored the defaults') end
    return true
end

--- After cfg:reset(): cjc cannot reset binds (the clear hook emptied them
--- before it took its snapshot), so the chords come back from the set's own.
function Set:reset()
    M.restoreDefaults(self.binds, self.defaults)
    self:cancel()
end

--- Drop an armed rebind (the editor also lets one lapse by itself once it is
--- no longer drawn).
function Set:cancel()
    local kb = package.loaded['akacross.keybinds']
    if type(kb) == 'table' and kb.cancel then kb.cancel() end
end

--- onWindowMessage, FIRST: an armed rebind takes the key (WM_KEYDOWN /
--- WM_SYSKEYDOWN only - KEYUP would bind on release) and the message is
--- consumed. Never while chat or a dialog has the keyboard: the capture would
--- swallow the player's text. -> true when the message was taken.
function Set:message(msg, wparam)
    if msg ~= 256 and msg ~= 260 then return false end
    local kb = package.loaded['akacross.keybinds']
    if type(kb) ~= 'table' or not kb.isCapturing or not kb.isCapturing() then return false end
    if busy('sampIsChatInputActive') or busy('sampIsDialogActive') or busy('isSampfuncsConsoleActive') then
        return false
    end
    if kb.captureMessage(msg, wparam) then
        if type(consumeWindowMessage) == 'function' then consumeWindowMessage(true, false) end
        return true
    end
    return false
end

--- The editor rows (akacross.keybinds), on the Keybinds tab - or on the
--- Interface tab through its `extras` when Menu is the only bind. `rows`
--- overrides the set's own (a sub-list drawn somewhere else: autobind's kits).
function Set:render(rows)
    require('akacross.keybinds').render(self.binds, rows or self.rows, not rows and self.extras or nil)
end

--- "ALT + J" for a bind (the editor's label), for a log line or a hint.
function Set:label(name)
    local kb = package.loaded['akacross.keybinds']
    local bind = self.binds[name]
    if not bind then return '' end
    if type(kb) == 'table' and kb.bindLabel then return kb.bindLabel(bind) end
    return #bind.Keys > 0 and table.concat(bind.Keys, '+') or 'unbound'
end

return M
