-- SPDX-License-Identifier: GPL-3.0-or-later
--[[
    akacross.commands - the chat commands this script registered, and only
    those, handed back on terminate (LIFE-4).

        local cmdM = modules.cmdM            -- {name = 'akacross.commands', var = 'cmdM'}
        cmdM.register('hud', function(params) ... end)
        ...
        function onScriptTerminate(script, quitGame)
            if script ~= thisScriptRef then return end
            terminating = true
            pcall(cmdM.release, quitGame)
            ...

    WHY A LIST AND NOT A LOOP OVER THE COMMAND TABLE

    Unregistering by name removes whoever holds the name now. A teardown that
    walks its command table also hits the names it skipped - autobind's
    registrar leaves a command whose claim another script owns - and misses
    the ones registered elsewhere (autobind's /ab and /autobind were never
    handed back). A script hands back what it registered, nothing else.

    NOTHING WHILE THE GAME QUITS

    onScriptTerminate(script, true) runs while samp.dll is tearing down; an
    SA-MP call then can fault. release(quitGame) unregisters nothing on quit -
    the commands go with the process.

    Module state is per Lua state, which is per script: one list per mod.

    A NAME LEFT BEHIND (0.2.0)

    A script instance that never got its onScriptTerminate (it died, or a
    reload skipped it) leaves its commands registered in SAMPFUNCS, and the
    next instance's sampRegisterChatCommand fails ("Command "hud" already
    exists") - while it still answered true, so the mod logged itself ready
    with a dead /hud until the game restarted. Each registration now records
    its holder (the script id, in the SAMPFUNCS global var akx_cmd_<name>);
    a name held by a script that is gone, or by an older instance of this
    same script, is taken over. A name another live script holds, or one
    with no record (not registered through here), is left alone and the
    failure is logged.
]]

local M = { _VERSION = '0.2.0' }  -- 0.2.0: a name a dead or older instance of this script left behind is taken over; failures are real and logged

-- Lines go to the script's logger (akacross.log); plain print without it.
local L do
    local ok, logM = pcall(require, 'akacross.log')
    L = (ok and type(logM) == 'table' and logM.scope) and logM.scope('commands') or setmetatable({}, {
        __index = function() return function(fmt, ...)
            print('[commands] ' .. (select('#', ...) > 0 and tostring(fmt):format(...) or tostring(fmt)))
        end end})
end

local registered, order = {}, {}

local function native(name)
    local fn = rawget(_G, name)
    if type(fn) == 'function' then return fn end
    return nil
end

local function forget(name)
    if not registered[name] then return end
    registered[name] = nil
    for i = #order, 1, -1 do
        if order[i] == name then table.remove(order, i) end
    end
end

local HOLDER = 'akx_cmd_'

local function me()
    local ok, id, name = pcall(function()
        local t = thisScript()
        return t.id, t.name
    end)
    if ok then return id, name end
end

local function holderOf(name)
    local isDef, get = native('isSampfuncsGlobalVarDefined'), native('getSampfuncsGlobalVar')
    if not (isDef and get) then return nil end
    local ok, defined = pcall(isDef, HOLDER .. name)
    if not (ok and defined) then return nil end
    local okGet, okVar, value = pcall(get, HOLDER .. name)
    if okGet and okVar and type(value) == 'number' and value ~= 0 then return value end
end

local function recordHolder(name, id)
    local set = native('setSampfuncsGlobalVar')
    if set and type(id) == 'number' then pcall(set, HOLDER .. name, id) end
end

-- Whose is the name now: 'gone' (a script that no longer runs), 'older' (an
-- earlier instance of this script), 'other' (a live script), or nil (no record).
local function holderState(name, myId, myName)
    local id = holderOf(name)
    if not id then return nil end
    if id == myId then return 'self' end
    local get = type(script) == 'table' and script.get
    if type(get) ~= 'function' then return 'other' end
    local ok, s = pcall(get, id)
    if not ok or s == nil then return 'gone' end
    local okName, n = pcall(function() return s.name end)
    if okName and n ~= nil and n == myName then return 'older' end
    return 'other'
end

local function defined(name)
    local isDef = native('sampIsChatCommandDefined')
    if not isDef then return nil end
    local ok, result = pcall(isDef, name)
    if ok then return result and true or false end
end

--- register(name, fn) -> true when SA-MP took it. Recorded for release().
--- A name left behind by a dead or older instance of this script is taken
--- over (see A NAME LEFT BEHIND); one another live script holds is not.
function M.register(name, fn)
    local reg = native('sampRegisterChatCommand')
    if not reg then return false end
    local unreg = native('sampUnregisterChatCommand')
    local myId, myName = me()
    if registered[name] then
        if unreg then pcall(unreg, name) end   -- ours already: replace the handler
    elseif defined(name) then
        local holder = holderState(name, myId, myName)
        if holder == 'gone' or holder == 'older' or holder == 'self' then
            if unreg then pcall(unreg, name) end
            L.warn('/%s was left registered by a script instance that is gone - taking it over', name)
        else
            L.warn('/%s is already registered by %s - not taken', name,
                holder == 'other' and 'another running script' or 'a script outside akacross')
            return false
        end
    end
    local ok, result = pcall(reg, name, fn)
    if not ok or result == false or defined(name) == false then
        L.warn('/%s could not be registered%s', name, ok and '' or (': ' .. tostring(result)))
        return false
    end
    recordHolder(name, myId)
    if not registered[name] then
        registered[name] = true
        order[#order + 1] = name
    end
    return true
end

--- unregister(name) -> true when it was ours. A name this script did not
--- register is left alone, whoever holds it.
function M.unregister(name)
    if not registered[name] then return false end
    forget(name)
    local unreg = native('sampUnregisterChatCommand')
    if unreg then pcall(unreg, name) end
    return true
end

--- onScriptTerminate: hand back every command this script registered, in
--- order - none while the game quits (samp.dll is going away with it).
function M.release(quitGame)
    local unreg = not quitGame and native('sampUnregisterChatCommand') or nil
    if unreg then
        local myId = me()
        for _, name in ipairs(order) do
            pcall(unreg, name)
            if holderOf(name) == myId then recordHolder(name, 0) end
        end
    end
    registered, order = {}, {}
end

--- The names registered, in order (a copy).
function M.list()
    local out = {}
    for i, name in ipairs(order) do out[i] = name end
    return out
end

--- True when this script registered `name`.
function M.owns(name) return registered[name] == true end

return M
