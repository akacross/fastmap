-- SPDX-License-Identifier: GPL-3.0-or-later
--[[
    akacross.perf_host - the one place every script's profile is read.

    Loaded once by MoonLoader import(), not by require(): the first
    akacross.perf client to poll imports it, so it is a script of its own that
    every instrumented mod reports to through EXPORTS.

        /perf          on or off, for every instrumented script at once -
                       SILENTLY: nothing is drawn
        /perf overlay  the on-screen table on or off (it costs frame time)
        /perf reset    start the numbers again (a new run)
        /perf report   the full table to logs\perf.log, the top of it to chat:
                       the WHOLE run, from /perf or /perf reset to now

    The overlay is off by default because it is not free: ~60 lines of D3DX
    text a frame, and with the wrappers it took the frame from 4.5 to 6.3 ms
    (/perfthreads, 2026-10-09) - the profiler was most of the "unexplained"
    time it reported. Every report also gives the frame from just before the
    run started, so what /perf itself costs is on the page.

    The switch is a SAMPFUNCS global (akacross.perf FLAG): 0 off, otherwise
    the run number. Clients poll it twice a second, so a run starts and stops
    everywhere within half a second.

    The frame is measured HERE, from this script's own onD3DPresent: the
    interval between presents is the frame as the player sees it, mods and
    game and driver together. A mod's ms/frame is its reported time per second
    divided by that frame rate; what no instrumented script accounts for is
    the game, the driver and every script that does not load akacross.perf.

    A report covers the whole run (0.4.0). Clients send their last second;
    the overlay shows the newest, and the host also adds every second of the
    run up, per script and row, with the frames presented meanwhile. Before,
    a report was the last second alone - the one spent typing /perf report
    with chat open - so "aim for a minute, then report" measured the typing.

    Drawn with MoonLoader's native renderer, not mimgui: no ImGui frame, no
    cursor, nothing for akacross.cursor to arbitrate.
]]
script_name('akacross.perf_host')
script_version('0.4.0')
script_properties('work-in-pause')
local _VERSION = '0.4.0'  -- 0.4.0: /perf report covers the whole run, not its last second; 0.3.1: MoonLoader's errors are archived to logs\\errors.log, with what led up to them; 0.3.0: silent by default, /perf overlay, the frame before the run; 0.2.2: RPC names only on RPC/packet rows; 0.2.1: /changed rows always listed; 0.2.0: idle rows counted, not listed

local perf = require('akacross.perf')
local now = perf.now

local hostLog do
    local ok, logM = pcall(require, 'akacross.log')
    hostLog = (ok and type(logM) == 'table' and logM.setup) and logM.setup{name = 'perf'} or nil
end
local function log(level, fmt, ...)
    if hostLog and hostLog[level] then hostLog[level](fmt, ...)
    else print('[perf] ' .. fmt:format(...)) end   -- print: no akacross.log in this state
end

local cmdOk, cmdM = pcall(require, 'akacross.commands')
if not cmdOk then cmdM = nil end

local STALE_MS = 3000

local run = 0
local reports = {}      -- script name -> {at, span, heap, rows}: its last second (the overlay)
local totals = {}       -- script name -> {span, heap, rows = {key -> row}}: the whole run (reports)
local overlayOn = false
local OVERLAY_SCRIPTS = 8
local offFrame = nil    -- {ms, fps} from the second before this run started

local function setFlag(value)
    if type(setSampfuncsGlobalVar) == 'function' then pcall(setSampfuncsGlobalVar, perf.FLAG, value) end
end

-- ------------------------------------------------------------------ names
-- "event:onReceiveRpc#93 core.lua" -> "event:onReceiveRpc ClientMessage(93) core.lua"
local rpcNames, packetNames = {}, {}
do
    local ok, raknet = pcall(require, 'samp.raknet')
    if ok and type(raknet) == 'table' then
        local function title(s) return (s:lower():gsub('^%l', string.upper)) end
        for name, id in pairs(raknet.RPC or {}) do rpcNames[id] = title(name) end
        for name, id in pairs(raknet.PACKET or {}) do packetNames[id] = title(name) end
    end
end
local function label(key)
    key = key:gsub('##[^ ]*', '')   -- ImGui's ###id / ##id suffix on a window name
    -- only an RPC or packet event's id is a name: "text#18" is a command index
    return (key:gsub('(Rpc)#(%d+)', function(kind, id)
        local named = rpcNames[tonumber(id)]
        return named and ('%s %s(%s)'):format(kind, named, id) or (kind .. '#' .. id)
    end):gsub('(Packet)#(%d+)', function(kind, id)
        local named = packetNames[tonumber(id)]
        return named and ('%s %s(%s)'):format(kind, named, id) or (kind .. '#' .. id)
    end))
end

-- ------------------------------------------------------------------ frames
local frames = {count = 0, sumMs = 0, worst = 0, last = nil, windowAt = 0,
                fps = 0, avgMs = 0, worstMs = 0}

-- every frame presented since the run started (or was reset)
local runFrames = {count = 0, sumMs = 0, worst = 0, startedAt = 0}
local function startRun()
    reports, totals = {}, {}
    runFrames.count, runFrames.sumMs, runFrames.worst, runFrames.startedAt = 0, 0, 0, now()
end

local function onPresentTick()
    local t = now()
    if frames.last then
        local dt = t - frames.last
        frames.count = frames.count + 1
        frames.sumMs = frames.sumMs + dt
        if dt > frames.worst then frames.worst = dt end
        if run ~= 0 then
            runFrames.count = runFrames.count + 1
            runFrames.sumMs = runFrames.sumMs + dt
            if dt > runFrames.worst then runFrames.worst = dt end
        end
    end
    frames.last = t
    if t - frames.windowAt >= 1000 then
        if frames.count > 0 then
            frames.fps = frames.count * 1000 / (t - frames.windowAt)
            frames.avgMs = frames.sumMs / frames.count
            frames.worstMs = frames.worst
        end
        frames.count, frames.sumMs, frames.worst, frames.windowAt = 0, 0, 0, t
    end
end

-- ----------------------------------------------------------------- the table
--[[
    One row per script: its top-level time (threads and events - the ui rows
    are inside onD3DPresent and would count twice), per frame and as a share
    of the frame, its single worst call, what it allocated per second, and
    its heap. `sections` are every row, sorted by time.

    whole = true: the run so far (totals, every frame since it started) - a
    script that stopped reporting still counts for the time it ran. Otherwise
    the last second (reports, the last second's frames), for the overlay.
]]
local function runFrame()
    if runFrames.count == 0 or runFrames.sumMs <= 0 then return nil end
    return {fps = runFrames.count * 1000 / runFrames.sumMs, ms = runFrames.sumMs / runFrames.count,
        worst = runFrames.worst, seconds = (now() - runFrames.startedAt) / 1000}
end

local function summarize(whole)
    local t = now()
    local wholeRun = whole and runFrame() or nil
    local fps = wholeRun and wholeRun.fps or (frames.fps > 0 and frames.fps or 60)
    local out = {mods = {}, totalMsPerFrame = 0, totalKbPerSec = 0}
    for name, r in pairs(wholeRun and totals or reports) do
        if (wholeRun or t - r.at <= STALE_MS) and r.span > 0 then
            local perSec = 1000 / r.span
            local ms, kb, worst, rows = 0, 0, 0, {}
            for _, row in ipairs(wholeRun and r.list or r.rows) do
                local key, rms, calls, rmax, rkb, nested = row[1], row[2], row[3], row[4], row[5], row[6] == 1
                if not nested then
                    ms, kb = ms + rms, kb + rkb
                    if rmax > worst then worst = rmax end
                end
                rows[#rows + 1] = {key = label(tostring(key)), msPerFrame = rms * perSec / fps,
                    calls = calls * perSec, max = rmax, kbPerSec = rkb * perSec, nested = nested}
            end
            table.sort(rows, function(a, b) return a.msPerFrame > b.msPerFrame end)
            local mod = {name = name, msPerFrame = ms * perSec / fps, worst = worst,
                kbPerSec = kb * perSec, heapKB = r.heap, sections = rows}
            out.mods[#out.mods + 1] = mod
            out.totalMsPerFrame = out.totalMsPerFrame + mod.msPerFrame
            out.totalKbPerSec = out.totalKbPerSec + mod.kbPerSec
        end
    end
    table.sort(out.mods, function(a, b) return a.msPerFrame > b.msPerFrame end)
    if wholeRun then
        out.fps, out.frameMs, out.worstFrameMs, out.seconds = wholeRun.fps, wholeRun.ms, wholeRun.worst, wholeRun.seconds
        out.lastFps, out.lastMs = frames.fps, frames.avgMs
    else
        out.fps, out.frameMs, out.worstFrameMs = frames.fps, frames.avgMs, frames.worstMs
    end
    return out
end

local function share(ms, frameMs) return frameMs > 0 and ms / frameMs * 100 or 0 end

local function reportLines(s, sectionsPerMod, maxMods)
    local lines = {}
    lines[#lines + 1] = ('frame %.2f ms avg, %.2f ms worst, %.0f fps | instrumented %.2f ms/frame (%.1f%%), %.0f KB/s allocated')
        :format(s.frameMs, s.worstFrameMs, s.fps, s.totalMsPerFrame, share(s.totalMsPerFrame, s.frameMs), s.totalKbPerSec)
    if s.seconds then
        lines[#lines + 1] = ('the whole run: %.1f s (the last second alone: %.2f ms, %.0f fps)')
            :format(s.seconds, s.lastMs or 0, s.lastFps or 0)
    end
    if offFrame then
        lines[#lines + 1] = ('before /perf: %.2f ms, %.0f fps - so the profiler adds ~%.2f ms (overlay %s)')
            :format(offFrame.ms, offFrame.fps, s.frameMs - offFrame.ms, overlayOn and 'on' or 'off')
    end
    lines[#lines + 1] = ('%-16s %8s %6s %8s %9s %9s'):format('script', 'ms/frame', '%', 'worst', 'KB/s', 'heap KB')
    for n, m in ipairs(s.mods) do
        if maxMods and n > maxMods then break end
        lines[#lines + 1] = ('%-16s %8.3f %6.1f %8.2f %9.1f %9.0f'):format(m.name:sub(1, 16), m.msPerFrame,
            share(m.msPerFrame, s.frameMs), m.worst, m.kbPerSec, m.heapKB)
        local shown, idle = 0, 0
        for _, r in ipairs(m.sections) do
            -- a row that cost nothing measurable (most RPC rows) is counted, not listed
            -- "/changed ..." rows are counts, not costs: always listed
            if r.msPerFrame < 0.0005 and r.kbPerSec < 0.05 and not r.key:find('/changed ', 1, true) then
                idle = idle + 1
            elseif shown < sectionsPerMod then
                shown = shown + 1
                lines[#lines + 1] = ('  %s%-46s %8.3f ms/f %7.2f worst %8.1f KB/s %7.1f/s')
                    :format(r.nested and '. ' or '', r.key:sub(1, r.nested and 44 or 46), r.msPerFrame, r.max, r.kbPerSec, r.calls)
            end
        end
        if idle > 0 and sectionsPerMod == math.huge then
            lines[#lines + 1] = ('  (+%d rows under 0.0005 ms/frame)'):format(idle)
        end
    end
    return lines
end

local function writeReport()
    local s = summarize(true)
    local dir = getWorkingDirectory() .. '\\logs'
    if type(createDirectory) == 'function' then pcall(createDirectory, dir) end
    local path = dir .. '\\perf.log'
    local f = io.open(path, 'a')
    if not f then return nil, s end
    f:write(('==== %s  run %d  (%d scripts reporting)\n'):format(os.date('%Y-%m-%d %H:%M:%S'), run, #s.mods))
    for _, line in ipairs(reportLines(s, math.huge)) do f:write(line, '\n') end
    f:write('\n')
    f:close()
    return path, s
end

-- ----------------------------------------------------------------- exports
EXPORTS = {}

-- Adds one second's rows to the run's: times, calls and allocation sum, the
-- worst call is the worst of any second. `list` is the rows in report form.
local function accumulate(name, span, heap, rows)
    local tot = totals[name]
    if not tot then tot = {span = 0, heap = 0, byKey = {}, list = {}}; totals[name] = tot end
    tot.span, tot.heap = tot.span + span, heap
    for _, row in ipairs(rows) do
        local key = tostring(row[1])
        local acc = tot.byKey[key]
        if not acc then
            acc = {key, 0, 0, 0, 0, row[6]}
            tot.byKey[key] = acc
            tot.list[#tot.list + 1] = acc
        end
        acc[2] = acc[2] + (tonumber(row[2]) or 0)
        acc[3] = acc[3] + (tonumber(row[3]) or 0)
        local rmax = tonumber(row[4]) or 0
        if rmax > acc[4] then acc[4] = rmax end
        acc[5] = acc[5] + (tonumber(row[5]) or 0)
    end
end

--- report(name, run, json) - one client's last second: kept for the overlay
--- and added to the run. A report for another run (sent before it saw a
--- reset) is dropped.
function EXPORTS.report(name, clientRun, json)
    if run == 0 or tonumber(clientRun) ~= run then return false end
    local ok, data = pcall(decodeJson, json)
    if not ok or type(data) ~= 'table' or type(data.rows) ~= 'table' then return false end
    local span, heap = tonumber(data.span) or 0, tonumber(data.heap) or 0
    name = tostring(name)
    reports[name] = {at = now(), span = span, heap = heap, rows = data.rows}
    if span > 0 then accumulate(name, span, heap, data.rows) end
    return true
end

function EXPORTS.running() return run end

-- ------------------------------------------------------------------ drawing
local font
local OVERLAY_X, OVERLAY_Y = 12, 240
local COLOR_TEXT, COLOR_DIM, COLOR_BG = 0xFFE0E0E0, 0xFF9A9A9A, 0xB0101010

local function drawOverlay()
    if run == 0 or not overlayOn or not font then return end
    local s = summarize()
    local lines = reportLines(s, 1, OVERLAY_SCRIPTS)
    local lineH = renderGetFontDrawHeight(font) + 1
    local width = 0
    for _, line in ipairs(lines) do
        local w = renderGetFontDrawTextLength(font, line)
        if w > width then width = w end
    end
    renderDrawBox(OVERLAY_X - 6, OVERLAY_Y - 4, width + 12, #lines * lineH + 8, COLOR_BG)
    for i, line in ipairs(lines) do
        local dim = line:sub(1, 2) == '  '
        renderFontDrawText(font, line, OVERLAY_X, OVERLAY_Y + (i - 1) * lineH, dim and COLOR_DIM or COLOR_TEXT)
    end
end

function onD3DPresent()
    onPresentTick()
    local ok, err = pcall(drawOverlay)
    if not ok then
        log('error', 'overlay: %s', tostring(err))
        run = 0
        setFlag(0)
    end
end

-- ----------------------------------------------------------------- command
local function say(text)
    if type(sampAddChatMessage) == 'function' then sampAddChatMessage('{6AB7FF}[perf]{FFFFFF} ' .. text, -1) end
end

local function command(params)
    local arg = tostring(params or ''):lower():match('^%s*(%S*)')
    if arg == 'report' then
        if run == 0 then say('Not running - /perf to start.') return end
        local path, s = writeReport()
        say(('Run of %.0f s: %.2f ms/frame instrumented of %.2f (%.0f fps). Top scripts:')
            :format(s.seconds or 0, s.totalMsPerFrame, s.frameMs, s.fps))
        for i = 1, math.min(5, #s.mods) do
            local m = s.mods[i]
            local top = m.sections[1]
            say(('%d. %s %.3f ms/f, %.0f KB/s%s'):format(i, m.name, m.msPerFrame, m.kbPerSec,
                top and (' - ' .. top.key) or ''))
        end
        say(path and ('Full table: ' .. path) or 'Could not write logs\\perf.log.')
    elseif arg == 'reset' then
        if run == 0 then say('Not running - /perf to start.') return end
        run = run + 1
        startRun()
        setFlag(run)
        say('Numbers reset.')
    elseif arg == 'overlay' then
        overlayOn = not overlayOn
        say(overlayOn and 'Overlay on (it costs frame time; /perf overlay to hide).' or 'Overlay off.')
    elseif arg == '' then
        if run == 0 then
            run = math.max(1, (tonumber(os.time()) or 1) % 100000)
            startRun()
            -- the frame as it was without the profiler, for every report
            offFrame = frames.avgMs > 0 and {ms = frames.avgMs, fps = frames.fps} or nil
            setFlag(run)
            say('Collecting silently for every script that loads akacross.perf. /perf report for the table, /perf overlay to see it on screen, /perf to stop.')
            log('info', 'run %d started', run)
        else
            run = 0
            reports, totals = {}, {}
            setFlag(0)
            say('Off.')
        end
    else
        say('/perf - on/off (silent); /perf overlay - on-screen table; /perf report - full table to logs\\perf.log; /perf reset')
    end
end

--[[
    ERRORS THAT OUTLIVE THE SESSION (0.3.1)

    MoonLoader and SAMPFUNCS both start their logs over at every launch, so
    a script that dies once in a long session (badge, 2026-10-10: "cannot
    resume non-suspended coroutine" from inside script.find, while another
    script vanished without a terminate line) is gone by the time anyone
    looks. This host is always running: every few seconds it reads what
    moonloader.log gained and appends each `(error)` to logs\errors.log, dated,
    with the lines that led up to it - what loaded, unloaded or ran - and its
    traceback. The file rolls over to errors.log.1 past 1 MB.
]]
local CONTEXT_LINES, ARCHIVE_MAX = 12, 1024 * 1024
-- One pass: what `source` gained since st.offset, errors appended to `target`.
local function archivePass(st, source, target)
    local out
    local function emit(line)
        if not out then
            local f = io.open(target, 'rb')
            local size = f and f:seek('end') or 0
            if f then f:close() end
            if size > ARCHIVE_MAX then os.remove(target .. '.1'); os.rename(target, target .. '.1') end
            out = io.open(target, 'ab')
            if not out then return end
        end
        out:write(line, '\r\n')
    end
    local f = io.open(source, 'rb')
    if not f then return end
    local size = f:seek('end') or 0
    if size < st.offset then st.offset, st.recent, st.capturing = 0, {}, false end   -- a new session started it over
    if size > st.offset then
        f:seek('set', st.offset)
        local chunk = f:read(size - st.offset) or ''
        local whole = chunk:match('^.*\n') or ''   -- complete lines only; the rest next time
        st.offset = st.offset + #whole
        for line in whole:gmatch('([^\n]*)\n') do
            line = line:gsub('\r$', '')
            local stamped = line:sub(1, 1) == '['
            if stamped and line:find('(error)', 1, true) then
                if not st.capturing then
                    emit(('==== %s  error in moonloader.log ===='):format(os.date('%Y-%m-%d')))
                    for _, r in ipairs(st.recent) do emit('  ' .. r) end
                end
                emit('> ' .. line)
                st.capturing = true
            elseif st.capturing and not stamped then
                emit('> ' .. line)   -- the traceback
            else
                if st.capturing then emit(''); st.capturing = false end
                st.recent[#st.recent + 1] = line
                if #st.recent > CONTEXT_LINES then table.remove(st.recent, 1) end
            end
        end
    end
    f:close()
    if out then out:close() end
end
_archivePass = archivePass   -- test seams (this script's own globals)
_command, _summarize, _reportLines, _onPresent = command, summarize, reportLines, onPresentTick

local function archiveErrors()
    local dir = getWorkingDirectory()
    local st = {offset = 0, recent = {}, capturing = false}
    while true do
        wait(3000)
        archivePass(st, dir .. '\\moonloader.log', dir .. '\\logs\\errors.log')
    end
end

function main()
    setFlag(0)   -- a fresh host is a fresh session: nothing collects until /perf
    lua_thread.create(function()
        local ok, err = pcall(archiveErrors)
        if not ok then log('warn', 'error archive stopped: %s', tostring(err)) end
    end)
    if not isSampLoaded() then return end
    while not isSampAvailable() do wait(100) end
    font = renderCreateFont('Consolas', 8, 4)   -- 4 = FCR_BORDER
    local register = cmdM and cmdM.register or sampRegisterChatCommand
    register('perf', function(params)
        local ok, err = pcall(command, params)
        if not ok then log('error', '/perf: %s', tostring(err)) end
    end)
    log('info', 'ready - /perf, /perf report, /perf reset')
    wait(-1)
end

function onScriptTerminate(scr, quitGame)
    if scr ~= thisScript() then return end
    setFlag(0)   -- clients stop collecting within half a second
    if cmdM then pcall(cmdM.release, quitGame) end
end
