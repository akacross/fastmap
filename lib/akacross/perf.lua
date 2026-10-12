-- SPDX-License-Identifier: GPL-3.0-or-later
--[[
    akacross.perf - where this script's share of the frame goes.

    One per Lua state (every MoonLoader script is its own). Loaded FIRST by
    the entry, before anything else is required:

        do local ok, perf = pcall(require, 'akacross.perf')
           if ok then perf.setup{env = getfenv(1)} end end

    /perf (registered by akacross.perf_host) switches every instrumented
    script on or off together; until then each one costs a flag check per
    wait() and per event handler call.

    WHAT IS MEASURED, AND WHY THESE POINTS

    A script only spends game-thread time when MoonLoader runs it, and
    MoonLoader runs a script in exactly two ways: it resumes a coroutine (main
    or a lua_thread) until the next wait(), or it calls an event handler. So:

      thread  the slice from a wait() returning to the next wait() call in
              the same coroutine, keyed by the source line of that next
              wait() - which names the loop it belongs to.
      event   every handler registered through addEventHandler (mimgui's
              frame and window messages, samp.events' RPCs and packets) and
              every global handler (function onWindowMessage...) - keyed by
              event and by the file that registered it; RPCs and packets also
              by their id.
      ui      each akacross.window draw (inside an onD3DPresent event, so
              NESTED: shown under it and not added to the total).

    Time is QueryPerformanceCounter (sub-microsecond). Allocation is the Lua
    heap delta across the section: net of anything a GC step freed inside
    it, so it is a floor, and a section that only frees reads as 0.

    THE ORDER MATTERS. setup() replaces the env's wait and addEventHandler, so
    a library that registers at require time (samp.events, akacross.mimgui)
    is only seen if this ran first; a module that cached `local wait = wait`
    before it is not.

    Reports go to the host once a second as JSON (only numbers, strings and
    JSON cross MoonLoader's Lua states). Turning the profiler on also wraps
    the global handlers; turning it off puts them back.
]]

local M = {_VERSION = '0.2.2'}  -- 0.2.2: a script that never waits is still switched (its own poller); 0.2.1: timed(); 0.2.0: exclusive coroutine time (resume/yield), events paused out of slices
M.HOST = 'akacross.perf_host'
M.FLAG = 'akacross_perf'          -- SAMPFUNCS global: 0 off, N > 0 = run N

local ffi = require('ffi')

-- ---------------------------------------------------------------- the clock
-- Private names (__asm__): autofps declares QueryPerformanceCounter with its
-- own types, and a second declaration of the same name in its state would
-- fail its cdef and cost it the frame limiter.
local now do
    local ok = pcall(ffi.cdef, [[
        int __stdcall akacross_perf_qpc(int64_t *count) __asm__("QueryPerformanceCounter");
        int __stdcall akacross_perf_qpf(int64_t *freq) __asm__("QueryPerformanceFrequency");
    ]])
    local box = ok and ffi.new('int64_t[1]')
    local okFreq, perMs = false, nil
    if box then
        okFreq = pcall(function()
            ffi.C.akacross_perf_qpf(box)
            local f = tonumber(box[0])
            if f and f > 0 then perMs = 1000 / f end
        end)
    end
    if okFreq and perMs then
        local qpc = ffi.C.akacross_perf_qpc
        now = function() qpc(box); return tonumber(box[0]) * perMs end
    else
        now = function() return os.clock() * 1000 end
    end
end
M.now = now
local gcount = collectgarbage

-- ------------------------------------------------------------------ state
local cfg = {name = '?', env = nil}
local on = false
M.on = false
local run = 0                         -- the FLAG value we are collecting for
local sections = {}                   -- key -> {ms, calls, max, kb, nested}
local windowStart = 0                 -- when this report window opened
local nextPoll, nextReport = 0, 0
local POLL_MS, REPORT_MS = 500, 1000

local function record(key, ms, kb, nested)
    local s = sections[key]
    if not s then
        s = {ms = 0, calls = 0, max = 0, kb = 0, nested = nested and true or false}
        sections[key] = s
    end
    s.ms = s.ms + ms
    s.calls = s.calls + 1
    if ms > s.max then s.max = ms end
    if kb > 0 then s.kb = s.kb + kb end
end

-- ui sections and anything else a library times by hand
function M.begin()
    if not on then return nil end
    return now(), gcount('count')
end
function M.finish(key, t0, m0, nested)
    if not t0 then return end
    record(key, now() - t0, gcount('count') - m0, nested)
end

--- timed(key, fn, ...) -> fn(...): one nested row for a step inside a loop or
--- a handler (autobind's main tick, fastmap's map passes). Nested, so it is
--- shown under what contains it and not added to the script's total. Off, it
--- is one flag check and a call.
local function finishTimed(key, t0, m0, ...)
    record(key, now() - t0, gcount('count') - m0, true)
    return ...
end
function M.timed(key, fn, ...)
    if not on then return fn(...) end
    return finishTimed(key, now(), gcount('count'), fn(...))
end

-- ------------------------------------------------------------- the host
local api, hostId, nextConnect = nil, nil, 0
local function connect()
    if type(script) ~= 'table' or type(import) ~= 'function' then return nil end
    local host = script.find(M.HOST)
    if api and host and host.id == hostId then return api end
    api, hostId = nil, nil
    local t = now()
    if t < nextConnect then return nil end
    nextConnect = t + 5000
    local ok, found = pcall(import, getWorkingDirectory() .. '\\lib\\akacross\\perf_host.lua')
    host = script.find(M.HOST)
    if ok and found and host then api, hostId = found, host.id end
    return api
end

local function flag()
    if type(isSampfuncsGlobalVarDefined) ~= 'function' then return 0 end
    local ok, defined = pcall(isSampfuncsGlobalVarDefined, M.FLAG)
    if not (ok and defined) then return 0 end
    local okGet, okVar, value = pcall(getSampfuncsGlobalVar, M.FLAG)
    return (okGet and okVar and tonumber(value)) or 0
end

local wrapGlobals, unwrapGlobals   -- below

local function report()
    local a = connect()
    if not a then return end
    local t = now()
    local span = t - windowStart
    if span <= 0 then return end
    local rows = {}
    for key, s in pairs(sections) do
        rows[#rows + 1] = {key, s.ms, s.calls, s.max, s.kb, s.nested and 1 or 0}
    end
    local ok, json = pcall(encodeJson, {name = cfg.name, span = span,
        heap = gcount('count'), rows = rows})
    if ok and json then pcall(a.report, cfg.name, run, json) end
    sections, windowStart = {}, t
end

-- Run from the wait() wrapper: in a coroutine, between this script's own
-- slices, so its cost is not charged to any of them.
local function poll(t)
    if t < nextPoll then return end
    nextPoll = t + POLL_MS
    connect()   -- loads the host (and its /perf) on the first poll
    local f = flag()
    if f > 0 and not on then
        on, M.on, run = true, true, f
        sections, windowStart, nextReport = {}, t, t + REPORT_MS
        wrapGlobals()
    elseif f > 0 and f ~= run then
        run = f                              -- /perf reset: a new run
        sections, windowStart, nextReport = {}, t, t + REPORT_MS
    elseif f <= 0 and on then
        on, M.on = false, false
        unwrapGlobals()
        sections = {}
    end
    if on and t >= nextReport then
        nextReport = t + REPORT_MS
        report()
    end
end

-- A source as a row names it: the path under lib/ without the akacross/
-- prefix or a trailing /init.lua ("mimgui/v1_72", "samp/events/core.lua"),
-- else the file name (an entry: "hud.lua").
local function shortPath(src)
    src = tostring(src or '?')
    local rel = src:match('[\\/]lib[\\/](.+)$') or src:match('^lib[\\/](.+)$')
    if rel then
        rel = rel:gsub('\\', '/'):gsub('^akacross/', ''):gsub('/init%.lua$', '')
        if rel:find('^samp/events') then return 'samp.events' end
        if rel:find('^mimgui/') then return 'mimgui' end
        return rel
    end
    local file = src:match('[^\\/]+$') or src
    if file == 'init.lua' then return src:match('([^\\/]+[\\/]init%.lua)$') or file end
    return file
end
M._shortPath = shortPath

-- ------------------------------------------------------------ wait slices
--[[
    EXCLUSIVE time per coroutine. A slice opens when a coroutine gets control
    back (wait() or coroutine.yield() returning, or its first resume) and
    closes at its next wait() or yield(), keyed by that call's line. While it
    resumes a child coroutine, or runs an event handler synchronously (a
    sampSendChat firing onSendRpc), the slice is PAUSED, so the child's time
    is the child's alone.

    Without that, hud's update loop - its own coroutine, `wait(5)` then
    `coroutine.yield()` back to main, which resumes it every pass - read as
    4.1 ms/frame: its slice ran on through the time it sat yielded, and main's
    slice counted the child's work again. The total came to 103% of the frame.
]]
local weak = {__mode = 'k'}
local openAt = setmetatable({}, weak)    -- coroutine -> ms the running part began
local openMem = setmetatable({}, weak)   -- coroutine -> heap KB then
local accMs = setmetatable({}, weak)     -- coroutine -> ms so far this slice
local accKB = setmetatable({}, weak)     -- coroutine -> KB so far this slice
local seen = setmetatable({}, weak)      -- coroutine -> had a slice opened
local siteKeys = {}                      -- source -> line -> key
local running = coroutine.running

local function startSlice(co)
    seen[co] = true
    accMs[co], accKB[co] = 0, 0
    openAt[co], openMem[co] = now(), gcount('count')
end

--- Stop the clock on `co`'s slice; true when one was running.
local function pauseSlice(co)
    local t0 = openAt[co]
    if not t0 then return false end
    accMs[co] = accMs[co] + (now() - t0)
    accKB[co] = accKB[co] + (gcount('count') - openMem[co])
    openAt[co] = nil
    return true
end

local function unpauseSlice(co)
    openAt[co], openMem[co] = now(), gcount('count')
end

-- Record a slice already paused. Pause FIRST, name second: naming it builds
-- a debug.getinfo table, which would otherwise be charged to the slice.
local function closeSlice(co, key)
    record(key, accMs[co], accKB[co], false)
    accMs[co], accKB[co] = nil, nil
end

local function endSlice(co, key)
    if pauseSlice(co) then closeSlice(co, key) end
end

local function siteKey(level)
    local info = debug.getinfo(level, 'Sl')
    if not info then return 'thread:?' end
    local src = info.short_src or '?'
    local byLine = siteKeys[src]
    if not byLine then byLine = {}; siteKeys[src] = byLine end
    local key = byLine[info.currentline]
    if not key then
        key = ('thread:%s:%d'):format(shortPath(src), info.currentline or 0)
        byLine[info.currentline] = key
    end
    return key
end

local pollerThread = setmetatable({}, weak)   -- setup's own poller: never a row

local function makeWait(realWait)
    return function(...)
        if on then
            local co = running()
            if co and not pollerThread[co] and pauseSlice(co) then closeSlice(co, siteKey(3)) end
        end
        realWait(...)
        poll(now())
        if on then
            local co = running()
            if co and not pollerThread[co] then startSlice(co) end
        end
    end
end

local function afterYield(...)
    if on then
        local co = running()
        if co then startSlice(co) end
    end
    return ...
end

local function afterResume(parent, paused, child, ...)
    if on then
        -- a child that finished takes its last slice with it
        if openAt[child] and coroutine.status(child) == 'dead' then endSlice(child, 'thread:(coroutine finished)') end
        if paused then unpauseSlice(parent) end
    end
    return ...
end

--- The script's coroutine table, with resume and yield that keep the books.
--- A proxy, not the shared library table: MoonLoader resumes lua_threads
--- from C, and moondev's own scheduler uses the real coroutine.resume.
local function makeCoroutine(real)
    local realResume, realYield = real.resume, real.yield
    return setmetatable({
        resume = function(co, ...)
            if not on then return realResume(co, ...) end
            local parent = running()
            local paused = parent and pauseSlice(parent) or false
            if type(co) == 'thread' and not seen[co] then startSlice(co) end
            return afterResume(parent, paused, co, realResume(co, ...))
        end,
        yield = function(...)
            if on then
                local co = running()
                if co and pauseSlice(co) then closeSlice(co, siteKey(3)) end
            end
            return afterYield(realYield(...))
        end,
    }, {__index = real})
end

-- ------------------------------------------------------------------ events
-- The registering file: the first Lua frame from `level` up (a pcall'd
-- addEventHandler would otherwise name "[C]").
local function srcOf(level)
    for l = level, level + 6 do
        local info = debug.getinfo(l, 'S')
        if not info then break end
        if info.what ~= 'C' then return shortPath(info.short_src) end
    end
    return '?'
end

-- RPC and packet events carry their id first: key them by it as well.
local BY_ID = {onReceiveRpc = true, onSendRpc = true, onReceivePacket = true, onSendPacket = true}

local function finishEvent(key, co, paused, t0, m0, ...)
    record(key, now() - t0, gcount('count') - m0, false)
    if paused then unpauseSlice(co) end
    return ...
end

-- A handler can run inside a coroutine's slice (sampSendChat fires
-- onSendRpc there): pause that slice so the time is counted once.
local function enterEvent()
    local co = running()
    local paused = co and pauseSlice(co) or false
    return co, paused
end

local function wrapHandler(event, origin, fn)
    local key = ('event:%s %s'):format(event, origin)
    if BY_ID[event] then
        local byId = {}
        return function(id, ...)
            if not on then return fn(id, ...) end
            local k = byId[id]
            if not k then
                k = ('event:%s#%s %s'):format(event, tostring(id), origin)
                byId[id] = k
            end
            local co, paused = enterEvent()
            return finishEvent(k, co, paused, now(), gcount('count'), fn(id, ...))
        end
    end
    return function(...)
        if not on then return fn(...) end
        local co, paused = enterEvent()
        return finishEvent(key, co, paused, now(), gcount('count'), fn(...))
    end
end

-- Global handlers MoonLoader calls by name. Wrapped while the profiler is on,
-- restored when it goes off. If MoonLoader looked a handler up once at load,
-- its rows simply never appear.
local GLOBAL_EVENTS = {
    'onD3DPresent', 'onWindowMessage', 'onReceiveRpc', 'onSendRpc', 'onReceivePacket',
    'onSendPacket', 'onScriptLoad', 'onSystemMessage', 'onD3DDeviceLost', 'onD3DDeviceReset',
}
local wrappedGlobals = {}   -- name -> {orig, wrapper}

function wrapGlobals()
    local env = cfg.env
    if not env then return end
    for _, name in ipairs(GLOBAL_EVENTS) do
        local fn = rawget(env, name)
        local w = wrappedGlobals[name]
        if type(fn) == 'function' and not (w and w.wrapper == fn) then
            local wrapper = wrapHandler(name, 'global', fn)
            wrappedGlobals[name] = {orig = fn, wrapper = wrapper}
            rawset(env, name, wrapper)
        end
    end
end

function unwrapGlobals()
    local env = cfg.env
    if not env then return end
    for name, w in pairs(wrappedGlobals) do
        -- only if nobody replaced it since: theirs is the current one
        if rawget(env, name) == w.wrapper then rawset(env, name, w.orig) end
        wrappedGlobals[name] = nil
    end
end

-- --------------------------------------------------------------------- setup
local installed = false

--- setup{env, name}: install the wrappers in this script's globals. `env` is
--- the entry's getfenv(1); `name` defaults to thisScript().name.
function M.setup(opts)
    opts = opts or {}
    if installed then return M end
    installed = true
    cfg.env = opts.env or _G
    cfg.name = opts.name
    if not cfg.name and type(thisScript) == 'function' then
        local ok, n = pcall(function() return thisScript().name end)
        cfg.name = ok and n or nil
    end
    cfg.name = tostring(cfg.name or '?')

    local env = cfg.env
    local realWait = env.wait
    if type(realWait) == 'function' then rawset(env, 'wait', makeWait(realWait)) end

    local realCo = env.coroutine
    if type(realCo) == 'table' and type(realCo.resume) == 'function' then
        rawset(env, 'coroutine', makeCoroutine(realCo))
    end

    --[[
        The /perf switch is polled from wait(). A script that never waits - only
        event handlers, like hzWallReplacer - would never see it, so every
        script gets a thread that waits twice a second. Kept out of the rows.
    ]]
    local lt = env.lua_thread
    if type(lt) == 'table' and type(lt.create) == 'function' and type(env.wait) == 'function' then
        local wrappedWait = env.wait
        pcall(lt.create, function()
            local co = running()
            if co then pollerThread[co] = true end
            while true do wrappedWait(POLL_MS) end
        end)
    end

    local realAdd = env.addEventHandler
    if type(realAdd) == 'function' then
        rawset(env, 'addEventHandler', function(event, fn, ...)
            if type(fn) ~= 'function' then return realAdd(event, fn, ...) end
            return realAdd(event, wrapHandler(event, srcOf(3), fn), ...)
        end)
    end
    return M
end

--- What is held right now (tests, and /perf report from inside a script).
function M.snapshot() return sections end
function M.name() return cfg.name end

-- Host tests drive the poll by hand.
M._poll = poll
M._makeWait = makeWait
M._makeCoroutine = makeCoroutine
M._wrapHandler = wrapHandler
function M._set(state)
    on, M.on = state and true or false, state and true or false
    if on then sections, windowStart = {}, now() end
end

return M
