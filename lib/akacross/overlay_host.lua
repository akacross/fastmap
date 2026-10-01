-- Loaded once by MoonLoader import(), not by require(). Each producer imports
-- this same script, whose EXPORTS functions execute in the owning Lua state.
script_name('akacross.overlay_host')
script_version('0.4.1')
script_properties('work-in-pause')
local _VERSION = '0.4.1'
local imgui = require('akacross.mimgui')
local bit = require('bit')
local ffi = require('ffi')
local native = require('akacross.draw')
local im = require('akacross.draw_imgui')
local queue = require('akacross.overlay_queue').new()
local windows = require('akacross.overlay_windows').new()
local toasts = require('akacross.overlay_toasts').new()
-- ONE number space and ONE override table for text and windows, so
-- /overlaylayer and the saved config reach both without knowing which is
-- which. queue.priorities is the table; windows just points at it.
windows.priorities = queue.priorities
local painter = require('akacross.overlay_painter').new(native, im, imgui)
local memory = require('memory')
local stopped, prepared = false, {}
-- stream ("<owner>:<name>") -> {tag -> width drawn}, from the last prepare
local measuredWidths = {}
local configPath = getWorkingDirectory() .. '\\config\\akacross\\overlay_layers.json'
-- This script's own logger (it is a separate Lua state from every mod), so
-- its failures reach logs\akacross.log like theirs; print without the module.
local hostLog do
    local ok, logM = pcall(require, 'akacross.log')
    hostLog = (ok and type(logM) == 'table' and logM.setup) and logM.setup{name = 'overlay_host'} or nil
end
local function log(err)
    -- every call is a failure path (a caught error), whatever its words say
    if hostLog then hostLog.error('%s', tostring(err)) else print('[overlays] ' .. tostring(err)) end
end
local function live(id, path)
    local s = script.get(id)
    return s ~= nil and s.path == path
end

-- Defined here, above every caller: as a local it is invisible to functions
-- declared earlier, which would resolve it as a nil global.
local function currentFrame() return memory.getuint32(0xB7CB4C) end

EXPORTS = {}
function EXPORTS.submit(id, path, name, frame, priority, backend, json)
    if stopped or not live(id, path) then return false end
    local ok, result = pcall(function()
        return queue:submit(id, path, name, frame, priority, backend, decodeJson(json))
    end)
    if not ok then log(result) end
    return ok and result == true
end

--[[
    Windows cannot be composited the way primitives are - see the header of
    akacross.overlay_windows. These two exports are the whole of the window
    protocol: say where you are and what layer you claim, then ask what is on
    top of you. Numbers and strings only, because that is all that crosses
    MoonLoader's separate Lua states.

    `visible` and the rect are numbers rather than a table for the same reason.
    visible = 0 retires the window immediately instead of letting it expire.
]]
function EXPORTS.declare(id, path, stream, frame, layer, x, y, w, h, visible)
    if stopped or not live(id, path) then return false end
    local ok, err = pcall(function()
        local rect = visible ~= 0 and {x = x, y = y, w = w, h = h} or nil
        return windows:declare(id, path, stream, frame, layer, rect, visible ~= 0)
    end)
    if not ok then log(err) end
    return ok and true or false
end

--- The stream covering this window, or '' when it is clear to draw. Only the
--- topmost is named: a producer yields the same way whatever is on top of it,
--- and naming one is enough to explain why in a log.
function EXPORTS.occluder(id, stream, frame)
    if stopped then return '' end
    local ok, result = pcall(function()
        local hit = windows:occluders(id, stream, frame, live)
        return hit[1] and hit[1].stream or ''
    end)
    if not ok then log(result); return '' end
    return result
end

--[[
    WINDOW COMPOSITING.

    A producer hands over its finished ImGui frame instead of drawing it -
    mimgui.DeferPresent - and this draws every producer's in layer order,
    after its own present. That is what makes cross-mod z-order possible at
    all: each script has its own renderer and its own ImGui context, so which
    one is on top is otherwise load order and nothing inside a script can
    change it. This script is always last, because import() runs from main().

    A script submits ONE frame for all of its windows, so the layer it sends
    is the highest its visible windows claim, and `seq` is a counter it bumps
    when one of them is focused. Sorting by (layer, seq) gives both things at
    once: fastmap's full map is always over a settings menu, and among menus
    on the same layer the one you last grabbed comes forward.

    The pointer is only valid until that producer's next NewFrame, which is
    next present - producers' handlers run before ours, so it is live now and
    must not be kept.
]]
--[[
    `seqOf` is the raise order, and THIS SCRIPT OWNS IT. A producer cannot keep
    its own counter: every script has its own Lua state, so two of them both
    counting from zero produce the same numbers and the comparison collapses
    into script id - which looks like it works until you raise the lower id and
    nothing moves. The number is handed out here, from one counter, and only
    to the script that actually won a click.
]]
local frames, seqOf, nextSeq = {}, {}, 0
-- The layer each script's frame was last painted at. `frames` is emptied by
-- every paint, and hit-testing happens between paints, so it is kept apart.
local paintedLayer = {}
local function seqOfOwner(o) return seqOf[o] or 0 end
local function layerOfOwner(o) return paintedLayer[o] end

function EXPORTS.present(id, path, layer, ptr, imguiVersion)
    if stopped or not live(id, path) then return false end
    -- Draw-data layouts differ across ImGui versions. Refuse the pointer so
    -- the producer draws locally when the host uses a different build.
    if (imguiVersion or '1.72') ~= (imgui._IMGUI_VERSION or '1.72')
       or type(imgui.RenderForeign) ~= 'function' then return false end
    frames[id] = {path = path, layer = layer, ptr = ptr}
    paintedLayer[id] = layer
    return true
end

--[[
    Did this script's window actually get clicked?

    Focus is per-ImGui-context, so two mods whose menus overlap BOTH see the
    click and neither can see the other. Only this script knows the real
    stacking, so it answers: true for the one window that is genuinely on top
    at that point, false for everyone else. The winner raises itself, which
    bumps its sequence, which is what brings it forward next frame.
]]
function EXPORTS.focusAt(id, path, stream, x, y)
    if stopped or not live(id, path) then return false end
    local ok, result = pcall(function()
        local owner, won = windows:pointOwner(currentFrame(), live, x, y,
                                              seqOfOwner, layerOfOwner)
        if owner ~= id or won ~= stream then return 0 end
        nextSeq = nextSeq + 1
        seqOf[id] = nextSeq
        return nextSeq
    end)
    if not ok then log(result); return 0 end
    return result or 0
end

--- Raise without arbitration: a window opened or focused by code. There is
--- no click, so nobody else can have a claim on it.
function EXPORTS.raise(id, path, stream)
    if stopped or not live(id, path) then return 0 end
    nextSeq = nextSeq + 1
    seqOf[id] = nextSeq
    return nextSeq
end

--[[
    Is another script's window on top at this point?

    What a producer's mimgui gate asks before letting a click, the wheel or
    the mouse position into its context (akacross.mimgui.gate). Answered with
    the same ranking the compositor paints with, so the script whose window
    is visible at the point is the only one that reacts. An empty point, or
    one where the asker is on top, is not covered.
]]
function EXPORTS.coveredAt(id, path, x, y)
    if stopped or not live(id, path) then return false end
    local ok, result = pcall(function()
        local owner = windows:pointOwner(currentFrame(), live, x, y,
                                         seqOfOwner, layerOfOwner)
        return owner ~= nil and owner ~= id
    end)
    if not ok then log(result); return false end
    return result
end

--[[
    One toast stack for every mod. Each mod's akacross.notifications reports
    its toasts' heights once a frame and gets back each toast's distance from
    the corner, so two mods toasting at once share the stack instead of
    drawing over each other. See akacross.overlay_toasts.
]]
function EXPORTS.toasts(id, path, corner, report)
    if stopped or not live(id, path) then return nil end
    local ok, result = pcall(function()
        return toasts:report(id, path, currentFrame(), corner, report, live)
    end)
    if not ok then log(result); return nil end
    return result
end

--[[
    What a producer's tagged text really measured when it was drawn, as
    "tag:width,...". The producer measured it with its own renderer; in a
    mixed frame this host drew it with ImGui, whose glyph widths differ, and
    drag boxes and screen-edge clamps have to use what is on screen. See
    overlay_painter. One frame behind, like everything else here.
]]
function EXPORTS.widths(id, path, stream)
    if stopped or not live(id, path) then return '' end
    local w = measuredWidths[id .. ':' .. tostring(stream)]
    if not w then return '' end
    local out = {}
    for tag, width in pairs(w) do out[#out + 1] = ('%s:%.1f'):format(tag, width) end
    return table.concat(out, ',')
end

local function paintForeign()
    local list = {}
    for id, f in pairs(frames) do
        if live(id, f.path) then list[#list + 1] = {id = id, f = f} end
    end
    frames = {}
    table.sort(list, function(a, b)
        if a.f.layer ~= b.f.layer then return a.f.layer < b.f.layer end
        local sa, sb = seqOf[a.id] or 0, seqOf[b.id] or 0
        if sa ~= sb then return sa < sb end
        return a.id < b.id
    end)
    for _, e in ipairs(list) do
        local ok, err = pcall(imgui.RenderForeign, ffi.cast('void*', e.f.ptr))
        if not ok then log(err) end
    end
end

-- Passive renderer: never claim mouse, keyboard, cursor, or player controls.
imgui.DisableInput = true
imgui.OnInitialize(function()
    imgui.GetIO().IniFilename = nil

    local io = imgui.GetIO()
    -- DisableInput only bypasses window messages. Win32 NewFrame also calls
    -- SetCursor, even when no overlay commands are visible.
    -- Opt out before the FIRST NewFrame so SA-MP keeps cursor ownership even
    -- while this always-active renderer has no commands to draw.
    io.ConfigFlags = bit.bor(io.ConfigFlags, imgui.ConfigFlags.NoMouseCursorChange)
    io.MouseDrawCursor = false
end)
local subscription = imgui.OnFrame(function() return not stopped end, function()
    local commands = queue:collect(memory.getuint32(0xB7CB4C), live)
    -- Suppress buffered HUD data immediately on pause rather than waiting a
    -- frame for producers to publish their hidden state.
    if isPauseMenuActive() or (isSampAvailable() and
        (sampIsScoreboardOpen() or sampGetChatDisplayMode() == 0 or isKeyDown(0x79))) then
        commands = {}
    end
    local ok, result, widths = pcall(function() return painter:prepare(commands) end)
    prepared = ok and result or {}
    if not ok then log(result) end
    measuredWidths = ok and widths or measuredWidths
end, function()
    local ok, err = pcall(function() painter:paint(prepared) end)
    if not ok then log(err) end
end)
subscription.HideCursor = true
subscription.LockPlayer = false

-- Registered after mimgui's handler (OnFrame above installed it), so this runs
-- after our own EndFrame: producers' windows land above the text streams we
-- paint, which is the order menus over HUD wants anyway.
addEventHandler('onD3DPresent', function()
    if stopped then return end
    local ok, err = pcall(paintForeign)
    if not ok then log(err) end
end)

local function message(text)
    sampAddChatMessage('[overlays] ' .. text, -1)
end
local function save()
    local dir = getWorkingDirectory() .. '\\config\\akacross'
    if not doesDirectoryExist(dir) then createDirectory(dir) end
    local f, err = io.open(configPath, 'w')
    if not f then message('Could not save layers: ' .. tostring(err)); return end
    f:write(encodeJson(queue.priorities)); f:close()
end
-- What a stream's layer actually is right now: the override if it has one,
-- otherwise the number its own script submitted.

--- Every stream the command can act on, text and window alike, as a set.
local function allStreams()
    local names = {}
    for _, s in pairs(queue.streams) do names[s.name] = true end
    for _, e in ipairs(windows:active(currentFrame(), live)) do names[e.stream] = true end
    return names
end

local function effective(stream)
    if queue.priorities[stream] then return queue.priorities[stream] end
    for _, s in pairs(queue.streams) do
        if s.name == stream then
            for _, packet in pairs(s.frames) do return packet.priority end
        end
    end
    for _, e in ipairs(windows:active(currentFrame(), live)) do
        if e.stream == stream then return e.layer end
    end
end

-- Two streams on the same layer fall back to stream name, which looks exactly
-- like the setting being ignored. Say so at the moment it is set, because
-- afterwards there is nothing on screen to tell them apart.
local function reportTies(name, number)
    local tied = {}
    for stream in pairs(allStreams()) do
        if stream ~= name and effective(stream) == number then tied[stream] = true end
    end
    for stream in pairs(tied) do
        local top = stream > name and stream or name
        message(('%s is also on layer %s; equal layers order by name, so %s draws on top')
            :format(stream, number, top))
    end
end

local function command(text)
    local name, value = text:match('^%s*(%S+)%s+(%S+)%s*$')
    local number = tonumber(value)
    if name and value == 'reset' then
        queue.priorities[name] = nil
        save(); message(name .. ': using its default priority')
    elseif name and number and number == number and math.abs(number) < math.huge then
        queue.priorities[name] = number
        save(); message(name .. ': layer ' .. number .. ' (higher draws on top)')
        reportTies(name, number)
    else
        message('/overlaylayer <stream> <number|reset>. Higher layers draw on top.')
        local names = allStreams()
        local sorted = {}
        for stream in pairs(names) do sorted[#sorted + 1] = stream end
        table.sort(sorted)
        for _, stream in ipairs(sorted) do
            message(('%s: layer %s (%s)'):format(stream, tostring(effective(stream) or '?'),
                queue.priorities[stream] and 'set here' or 'script default'))
        end
    end
end

function main()
    local f = io.open(configPath, 'r')
    if f then
        local text = f:read('*a'); f:close()
        local ok, data = pcall(decodeJson, text)
        if ok and type(data) == 'table' then
            for name, value in pairs(data) do
                if type(name) == 'string' and type(value) == 'number'
                    and value == value and math.abs(value) < math.huge then
                    queue.priorities[name] = value
                end
            end
        end
    end
    while not isSampAvailable() do wait(100) end
    sampRegisterChatCommand('overlaylayer', command)
    wait(-1)
end

function onScriptTerminate(scr, quitGame)
    queue:remove(scr.id)
    windows:remove(scr.id)
    toasts:remove(scr.id)
    frames[scr.id] = nil
    seqOf[scr.id] = nil
    paintedLayer[scr.id] = nil
    if scr == thisScript() then
        stopped = true
        -- D3D may already be gone on process exit. On an ordinary reload the
        -- context and device are still usable, so release owned resources.
        if not quitGame and imgui.IsInitialized() then
            local previous = imgui.GetCurrentContext()
            imgui.SwitchContext()
            local ok, err = pcall(function() painter:release() end)
            imgui.SetCurrentContext(previous)
            if not ok then log(err) end
        end
    end
end
