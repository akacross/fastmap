-- Only numbers, strings and JSON cross MoonLoader's separate Lua states.
local M = {_VERSION = '0.1.7'}  -- 0.1.7: hold(); 0.1.6: send() - keep or submit, with /perf rows; 0.1.5: keep()
-- The default for this library's `log` option: the script's logger
-- (akacross.log, level read from each line's words), or print without it.
local DEFAULT_LOG do
    local ok, logM = pcall(require, 'akacross.log')
    DEFAULT_LOG = (ok and type(logM) == 'table' and logM.scope) and logM.scope('overlays').line or print
end
M.HOST = 'akacross.overlay_host'

function M.new(name, priority, env)
    env = env or {}
    local owner = env.owner
    local find = env.find or function() return script.find(M.HOST) end
    local clock = env.clock or os.clock
    local frame = env.frame or function() return require('memory').getuint32(0xB7CB4C) end
    local encode = env.encode or encodeJson
    local connect = env.connect or function()
        return import(getWorkingDirectory() .. '\\lib\\akacross\\overlay_host.lua')
    end
    local log = env.log or DEFAULT_LOG
    local reported = false
    local function failed(reason)
        if not reported then
            log('[overlays] ' .. name .. ': drawing locally; central renderer unavailable: ' .. tostring(reason))
            reported = true
        end
    end
    local api, hostId, retry = nil, nil, 0
    local client = {}

    function client:ready()
        if not owner then
            if type(thisScript) ~= 'function' then return false end
            owner = thisScript()
        end
        local host = find()
        if api and host and host.id == hostId then return true end
        api, hostId = nil, nil
        if clock() < retry then return false end
        retry = clock() + 2
        local ok, found, reason = pcall(connect)
        host = find()
        if ok and found and host then
            api, hostId = found, host.id
            return true
        end
        failed(ok and (reason or 'owner script not running') or found)
        return false
    end

    --- keep() -> true when the host now holds this stream's last submission
    --- for this frame too (the commands did not change). False - not
    --- connected, a host older than 0.4.3 without keep, nothing to keep - means
    --- submit in full; never an error and never a reconnect.
    function client:keep()
        if not self:ready() then return false end
        local fn = api.keep
        if type(fn) ~= 'function' then return false end
        local ok, result = pcall(fn, owner.id, owner.path, name, frame())
        return ok and result == true
    end

    --- hold() -> true when the host paints this script's last presented
    --- window frame again this frame (mimgui HOLD: no frame was rendered).
    --- False - not connected, an older host, nothing to hold - means render.
    function client:hold()
        if not self:ready() then return false end
        local fn = api.hold
        if type(fn) ~= 'function' then return false end
        local ok, result = pcall(fn, owner.id, owner.path)
        return ok and result == true
    end

    --[[
        send(backend, commands) -> accepted. What a producer calls every frame:
        commands equal to the last ones the host accepted (op, layer, align,
        tag, every argument - a font description element by element) become
        keep(), anything else a full submit. A HUD's frame is usually the
        same as the last one; autobind's text elements submitted in full every
        frame, which made the host rebuild its whole list every frame
        (/perf "ui:overlay/changed collect: new packet autobind:elements").

        /perf rows per stream: ui:<name>/kept, /sent, and /changed <command>
        naming what made a sent frame different.
    ]]
    local lastSent, lastBackend
    local perfModule, perfKeys

    local function sameArg(a, b)
        if a == b then return true end
        if type(a) ~= 'table' or type(b) ~= 'table' or #a ~= #b then return false end
        for i = 1, #a do
            if a[i] ~= b[i] then return false end
        end
        return true
    end

    local function differs(x, y)
        if x.op ~= y.op or x.layer ~= y.layer or x.align ~= y.align or x.tag ~= y.tag then
            return 'op/layer'
        end
        local ax, ay = x.args, y.args
        if #ax ~= #ay then return 'args' end
        for j = 1, #ay do
            if not sameArg(ax[j], ay[j]) then return j end
        end
        return nil
    end

    local function firstChange(a, b)
        if not a then return 'first frame' end
        if #a ~= #b then return ('count %d -> %d'):format(#a, #b) end
        for i = 1, #b do
            local why = differs(a[i], b[i])
            if why then return ('%s#%d %s'):format(tostring(b[i].op), i, type(why) == 'number' and ('arg ' .. why) or why) end
        end
        return 'unchanged'
    end

    local function same(a, b)
        if #a ~= #b then return false end
        for i = 1, #b do
            if differs(a[i], b[i]) then return false end
        end
        return true
    end

    local function row(suffix, t0, m0)
        local key = perfKeys[suffix]
        if not key then key = ('ui:%s/%s'):format(name, suffix); perfKeys[suffix] = key end
        perfModule.finish(key, t0, m0, true)
    end

    function client:send(backend, commands)
        if perfModule == nil then
            local ok, p = pcall(require, 'akacross.perf')
            perfModule, perfKeys = ok and type(p) == 'table' and p or false, {}
        end
        local t0, m0
        if perfModule and perfModule.on then t0, m0 = perfModule.begin() end
        if lastSent and lastBackend == backend and same(lastSent, commands) and self:keep() then
            if t0 then row('kept', t0, m0) end
            return true
        end
        if t0 then
            local t1, m1 = perfModule.begin()
            row('changed ' .. firstChange(lastBackend == backend and lastSent or nil, commands), t1, m1)
        end
        if self:submit(backend, commands) then
            lastSent, lastBackend = commands, backend
            if t0 then row('sent', t0, m0) end
            return true
        end
        lastSent = nil
        return false
    end

    function client:submit(backend, commands)
        if not self:ready() then return false end
        local ok, result = pcall(function()
            return api.submit(owner.id, owner.path, name, frame(), priority or 0,
                backend, encode(commands))
        end)
        if not ok or result ~= true then
            api, hostId = nil, nil
            retry = clock() + 2
            failed(ok and 'submission rejected' or result)
            return false
        end
        reported = false
        return true
    end
    --[[
        Window layering. `submit` ships primitives for the host to draw;
        these two do NOT - a window is drawn by its own script, and all the
        host does is arbitrate who stands down. See akacross.overlay_windows.

        declare(stream, layer, rect, visible) publishes where a window is.
        `rect` is {x, y, w, h}; pass visible = false (rect optional) the frame
        it closes, so it retires at once instead of expiring.
    ]]
    function client:declare(stream, layer, rect, visible)
        if not self:ready() then return false end
        local r = rect or {x = 0, y = 0, w = 0, h = 0}
        local ok, result = pcall(function()
            return api.declare(owner.id, owner.path, stream, frame(), layer,
                r.x, r.y, r.w, r.h, visible and 1 or 0)
        end)
        if not ok or result ~= true then
            api, hostId = nil, nil
            retry = clock() + 2
            failed(ok and 'declaration rejected' or result)
            return false
        end
        return true
    end

    --- The stream on top of this window, or nil when it is clear to draw.
    --- Unavailable host means nil: drawing is the safe failure, not hiding.
    function client:occluder(stream)
        if not self:ready() then return nil end
        local ok, result = pcall(function()
            return api.occluder(owner.id, stream, frame())
        end)
        if not ok or type(result) ~= 'string' or result == '' then return nil end
        return result
    end

    --- Hand this script's finished frame to the host to draw. `ptr` is an
    --- ImDrawData* as an integer; it is only valid for this present.
    function client:present(layer, ptr, imguiVersion)
        if not api then return false end
        local ok, result = pcall(function()
            return api.present(owner.id, owner.path, layer, ptr, imguiVersion)
        end)
        return ok and result == true
    end

    --- Was this stream genuinely the window clicked at (x, y)? Focus is
    --- per-context, so only the host can tell the real winner from the
    --- several scripts that each saw the same click. Returns the raise number
    --- the host assigned, or nil if another script won it.
    function client:focusAt(stream, x, y)
        if not api then return nil end
        local ok, result = pcall(function()
            return api.focusAt(owner.id, owner.path, stream, x, y)
        end)
        if not ok or type(result) ~= 'number' or result <= 0 then return nil end
        return result
    end

    --- Bring this stream's script forward unconditionally: a window opened or
    --- focused by code, where there is no click for focusAt to arbitrate.
    --- Returns the raise number, or nil when the host is older and lacks it.
    function client:raise(stream)
        if not api or type(api.raise) ~= 'function' then return nil end
        local ok, result = pcall(function()
            return api.raise(owner.id, owner.path, stream)
        end)
        if not ok or type(result) ~= 'number' or result <= 0 then return nil end
        return result
    end

    --- Is another script's window on top at client point (x, y)? False when
    --- the host is unreachable: delivering input is the safe failure.
    function client:coveredAt(x, y)
        if not api or type(api.coveredAt) ~= 'function' then return false end
        local ok, result = pcall(function()
            return api.coveredAt(owner.id, owner.path, x, y)
        end)
        return ok and result == true
    end

    --[[
        The shared toast stack (akacross.overlay_toasts): report this script's
        toasts as "id:room,..." and get "id:offset,..." back, or nil when there
        is no host, or it is older and has no stack, in which case the caller
        stacks locally. An empty report retires this script from the stack.
    ]]
    function client:toasts(corner, report)
        if not self:ready() or type(api.toasts) ~= 'function' then return nil end
        local ok, result = pcall(function()
            return api.toasts(owner.id, owner.path, corner, report)
        end)
        if not ok then
            api, hostId = nil, nil
            retry = clock() + 2
            failed(result)
            return nil
        end
        return type(result) == 'string' and result or nil
    end

    --- Whether the connected host has an export by that name. A host is a
    --- separate script that can be older than this file (it stays loaded
    --- across a mod's update until the game restarts), so a producer asks
    --- before it relies on newer behaviour.
    function client:supports(export)
        return api ~= nil and type(api[export]) == 'function'
    end

    --- The widths the host drew this stream's tagged text at ({tag = px}),
    --- or nil without a host that measures. See overlay_painter.
    function client:widths(stream)
        if not api or type(api.widths) ~= 'function' then return nil end
        local ok, result = pcall(function()
            return api.widths(owner.id, owner.path, stream)
        end)
        if not ok or type(result) ~= 'string' then return nil end
        local out = {}
        for tag, width in result:gmatch('([^:,]+):([^,]+)') do
            out[tonumber(tag) or tag] = tonumber(width)
        end
        return out
    end

    --- True once the host is reachable, without forcing a connect attempt.
    function client:connected() return api ~= nil end

    return client
end
return M
