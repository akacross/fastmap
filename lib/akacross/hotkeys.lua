-- UI-free keybind runtime shared by scripts that must work without mimgui.
local M = { _VERSION = '0.1.1' }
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

-- Longest chord first, with shared debounce and protected action dispatch.
function M.poller(binds, actions, opts)
    opts = opts or {}
    local lastFired, order = {}, {}
    for name in pairs(binds) do order[#order + 1] = name end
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

    return function()
        if opts.allow and not opts.allow() then return end
        table.sort(order, longer) -- rebinds may change chord lengths
        local now = clock()
        for _, name in ipairs(order) do
            local bind = binds[name]
            if bind.Toggle[0] and #bind.Keys > 0 and #bind.Types > 0 and match(bind) then
                if not lastFired[name] or (now - lastFired[name]) >= debounce then
                    local action = actions[name]
                    if action then
                        local ok, err = pcall(action)
                        if not ok then report(name, err) end
                    end
                    lastFired[name] = now
                end
            end
        end
    end
end

return M
