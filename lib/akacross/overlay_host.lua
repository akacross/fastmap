-- Loaded once by MoonLoader import(), not by require(). Each producer imports
-- this same script, whose EXPORTS functions execute in the owning Lua state.
script_name('akacross.overlay_host')
script_version('0.6.0')
script_properties('work-in-pause')

-- /perf (akacross.perf): first, so it sees this script's waits and handlers. Inert until /perf.
do local ok, perf = pcall(require, 'akacross.perf'); if ok then perf.setup{env = getfenv(1)} end end
local _VERSION = '0.6.1'  -- 0.6.1: no HUD text while open.mp's in-game server browser is up (akacross.omp_browser); 0.6.0: /layout - every mod's on-screen elements move and resize at once (akacross.window layout edit), with a banner while it lasts; 0.5.2: a frame whose lists disagree with its totals is skipped, never handed to the renderer (it would write past the vertex buffer); 0.5.1: our own frame is deferred into the composite and held while the streams are unchanged; 0.5.0: every producer's frame drawn in one RenderDrawData (1.72); 0.4.9: a held script's windows stay declared (clicks, cover); 0.4.8: stored frames forgotten on device lost/reset; 0.4.7: a frame is painted while presented or held this frame or the last; 0.4.6: EXPORTS.hold paints a producer's last frame again; 0.4.5: /perf rows say why collect rebuilt; 0.4.4: /perf rows per frame step; 0.4.3: EXPORTS.keep; 0.4.2: profiled by /perf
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

--- keep(id, path, name, frame) -> true when the stream's last packet stands for
--- `frame` too: a producer whose commands did not change since its last
--- submit sends this instead (akacross.draw), so nothing is encoded, copied
--- across states or decoded. False: submit in full.
function EXPORTS.keep(id, path, name, frame)
    if stopped or not live(id, path) then return false end
    local ok, result = pcall(queue.keep, queue, id, path, name, frame)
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
local seqOf, nextSeq = {}, 0
--[[
    Each script's last presented frame: id -> {path, layer, ptr, at}. `at` is
    the game frame it was last presented or held in, and it is painted while
    that is this frame or the one before. Not "presented since the last paint":
    MoonLoader dispatches onD3DPresent in no fixed order, and once a producer
    renders only at its refresh rate (window REFRESH), a frame in which it
    renders AFTER this paint had neither a hold nor a present yet - radio's
    controls went blank 30 times a second. Within the grace frame the previous
    draw data stands in; a producer that stops is gone one frame later.
]]
local lastFrame = {}
local FRAME_MOD = 4294967296
local function current(f) return f.at and ((currentFrame() - f.at) % FRAME_MOD) <= 1 end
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
    lastFrame[id] = {path = path, layer = layer, ptr = ptr, at = currentFrame()}
    paintedLayer[id] = layer
    return true
end

--[[
    hold(id, path) -> true when this script's last presented frame is painted
    again this frame. A producer whose visible windows are all passive
    overlays with a refresh rate (akacross.app) runs no ImGui frame between
    refreshes - mimgui HOLD - so its draw data is exactly what it last
    rendered and stays valid: painting it again costs the producer nothing.
    False: nothing to hold (a reloaded host); the producer renders next frame.
]]
function EXPORTS.hold(id, path)
    if stopped or not live(id, path) then return false end
    local entry = lastFrame[id]
    if not entry or entry.path ~= path then return false end
    entry.at = currentFrame()
    paintedLayer[id] = entry.layer
    -- still on screen, so still there for clicks and cover (overlay_windows)
    windows:touch(id, entry.at)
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

--[[
    The composite: every producer's last frame, in layer order. 1.72 draw data
    is a list of self-contained draw lists, and the DX9 renderer already walks
    such a list into ONE vertex buffer under ONE state setup - so the frames
    are drawn as a single ImDrawData holding all their lists in paint order,
    not one RenderForeign each: a full state capture, buffer upload and setup
    per producer was most of this step (/perf: 0.195 ms/frame for 6-8 frames).
    The order of lists is the order of painting, so layering is unchanged.
    Other ImGui versions (1.92's draw data also carries its context's texture
    updates) and frames that disagree on the display still draw one by one.
]]
local MERGE = (imgui._IMGUI_VERSION or '1.72') == '1.72' and pcall(ffi.typeof, 'ImDrawData')
local mergedBox = MERGE and ffi.new('ImDrawData[1]') or nil   -- RenderForeign takes a pointer
local merged = mergedBox and mergedBox[0] or nil
local mergedLists, mergedCap = nil, 0
local order, orderN = {}, 0
local function byPaint(a, b)
    local fa, fb = lastFrame[a], lastFrame[b]
    if fa.layer ~= fb.layer then return fa.layer < fb.layer end
    local sa, sb = seqOf[a] or 0, seqOf[b] or 0
    if sa ~= sb then return sa < sb end
    return a < b
end

-- The host's own frame (the primitive streams), deferred by mimgui to here so
-- it is drawn in the same call, first - under every producer's windows, as it
-- was when mimgui drew it in its own handler. Valid until this context's next
-- NewFrame; a held frame simply draws it again. Forgotten on device loss.
local ownData = nil

--[[
    A frame is checked before it reaches the renderer (1.72, whose layout is
    known here). ImGui's DX9 renderer sizes the vertex and index buffers from
    TotalVtxCount/TotalIdxCount and then copies every list into them: a frame
    whose lists hold more than its totals say - draw data from a context that
    has since been destroyed, or memory overwritten - writes past the locked
    buffer into DXVK's heap, which surfaces later and elsewhere (a corrupted
    free list in d3d9.dll on alt-tab, 2026-10-11). A frame that fails is
    skipped and forgotten, and said once per script.
]]
local MAX_LISTS, MAX_ITEMS = 4096, 4 * 1024 * 1024
local refused = {}
local function counted(d)
    local n = d.CmdListsCount
    if n < 0 or n > MAX_LISTS or (n > 0 and d.CmdLists == nil) then return nil end
    local vtx, idx = 0, 0
    for j = 0, n - 1 do
        local l = d.CmdLists[j]
        if l == nil then return nil end
        local v, i = l.VtxBuffer.Size, l.IdxBuffer.Size
        if v < 0 or i < 0 or v > MAX_ITEMS or i > MAX_ITEMS then return nil end
        vtx, idx = vtx + v, idx + i
    end
    if vtx ~= d.TotalVtxCount or idx ~= d.TotalIdxCount then return nil end
    return vtx, idx
end
local function refuse(id, why)
    lastFrame[id] = nil
    if not refused[id] then
        refused[id] = true
        local s = script.get(id)
        log(('skipped a frame from %s: %s'):format(s and s.name or tostring(id), why))
    end
end

local function renderOneByOne()
    if ownData ~= nil then
        local ok, err = pcall(imgui.RenderForeign, ownData)
        if not ok then log(err) end
    end
    for i = 1, orderN do
        local id = order[i]
        local f = lastFrame[id]
        if f then
            if MERGE and not counted(ffi.cast('ImDrawData*', f.ptr)) then
                refuse(id, 'its lists disagree with its totals')
            else
                local ok, err = pcall(imgui.RenderForeign, ffi.cast('void*', f.ptr))
                if not ok then log(err) end
            end
        end
    end
end

local function paintForeign()
    local now = currentFrame()
    for i = orderN, 1, -1 do order[i] = nil end
    orderN = 0
    for id, f in pairs(lastFrame) do
        if not live(id, f.path) then lastFrame[id] = nil
        elseif f.at and ((now - f.at) % FRAME_MOD) <= 1 then orderN = orderN + 1; order[orderN] = id end
    end
    if orderN == 0 and ownData == nil then return end
    if orderN > 1 then table.sort(order, byPaint) end
    if not merged or orderN + (ownData ~= nil and 1 or 0) == 1 then return renderOneByOne() end

    local count, idx, vtx, first = 0, 0, 0, nil
    local skip = nil   -- [i] = true: refused below, left out of the merge
    for i = 0, orderN do
        local d = i == 0 and ownData or (i > 0 and ffi.cast('ImDrawData*', lastFrame[order[i]].ptr)) or nil
        if d ~= nil and d.Valid and d.CmdListsCount > 0 then
            local v, x = counted(d)
            if not v then
                skip = skip or {}
                skip[i] = true
                if i == 0 then ownData = nil; log('skipped our own frame: its lists disagree with its totals')
                else refuse(order[i], 'its lists disagree with its totals') end
            else
                if not first then first = d
                elseif d.DisplayPos.x ~= first.DisplayPos.x or d.DisplayPos.y ~= first.DisplayPos.y
                    or d.DisplaySize.x ~= first.DisplaySize.x or d.DisplaySize.y ~= first.DisplaySize.y then
                    return renderOneByOne()
                end
                -- the totals the renderer sizes its buffers by: what was counted
                count, idx, vtx = count + d.CmdListsCount, idx + x, vtx + v
            end
        end
    end
    if count == 0 then return end
    if count > mergedCap then
        mergedCap = math.max(count, mergedCap * 2, 16)
        mergedLists = ffi.new('ImDrawList*[?]', mergedCap)
    end
    local n = 0
    for i = 0, orderN do
        local f = i > 0 and lastFrame[order[i]] or nil
        local d = i == 0 and ownData or (f and ffi.cast('ImDrawData*', f.ptr)) or nil
        if d ~= nil and d.Valid and not (skip and skip[i]) then
            for j = 0, d.CmdListsCount - 1 do mergedLists[n] = d.CmdLists[j]; n = n + 1 end
        end
    end
    merged.Valid, merged.CmdLists, merged.CmdListsCount = true, mergedLists, n
    merged.TotalIdxCount, merged.TotalVtxCount = idx, vtx
    merged.DisplayPos, merged.DisplaySize, merged.FramebufferScale = first.DisplayPos, first.DisplaySize, first.FramebufferScale
    local ok, err = pcall(imgui.RenderForeign, mergedBox)
    if not ok then log(err) end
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
    -- our own frame is drawn by the composite, with every producer's
    if type(imgui.DeferPresent) == 'function' then
        imgui.DeferPresent(function(drawData) ownData = ffi.cast('ImDrawData*', drawData) end)
    end
end)
-- /perf rows for this frame's steps (akacross.perf.timed); a plain call while off.
local perfOk, perfM = pcall(require, 'akacross.perf')
local timed = (perfOk and type(perfM) == 'table' and perfM.timed) or function(_, fn, ...) return fn(...) end
local missKeys = {}
local function collectNow()
    local result = queue:collect(memory.getuint32(0xB7CB4C), live)
    -- /perf: how often the sorted list is reused, and why it was rebuilt
    if perfOk and perfM.on then
        local why = queue.lastMiss
        local key = why and missKeys[why]
        if why and not key then key = 'ui:overlay/changed collect: ' .. why; missKeys[why] = key end
        local t0, m0 = perfM.begin()
        perfM.finish(key or 'ui:overlay/changed collect: reused', t0, m0, true)
    end
    return result
end
local function prepareNow(commands) return painter:prepare(commands) end
local function paintNow() painter:paint(prepared) end

local EMPTY = {}
-- open.mp's in-game server browser (akacross.omp_browser): it takes the
-- screen like the pause menu, and is drawn before us. false = not installed.
local ompBrowser
local function ompBrowserOpen()
    if ompBrowser == nil then
        local ok, mod = pcall(require, 'akacross.omp_browser')
        ompBrowser = ok and type(mod) == 'table' and type(mod.open) == 'function' and mod or false
    end
    if not ompBrowser then return false end
    local ok, open = pcall(ompBrowser.open)
    return ok and open == true
end
local function frameCommands()
    local commands = timed('ui:overlay/collect', collectNow)
    -- Suppress buffered HUD data immediately on pause rather than waiting a
    -- frame for producers to publish their hidden state.
    if isPauseMenuActive() or ompBrowserOpen() or (isSampAvailable() and
        (sampIsScoreboardOpen() or sampGetChatDisplayMode() == 0 or isKeyDown(0x79))) then
        commands = EMPTY
    end
    return commands
end

--[[
    HOLD for our own frame. The streams are collected every frame - in
    CanHold, which mimgui asks before deciding - and when the list is the one
    painted last frame (overlay_queue hands back the same table while nothing
    changed: 335 of 337 frames in /perf), nothing is built: no NewFrame, no
    paint, no Render, and the composite draws the last frame's data again.
    Never while a glyph waits for the atlas, nor for a native-only frame (the
    native renderer draws to the screen, not into the draw data), nor before
    our frame has been deferred once.
]]
local pending, pendingFrame, paintedCommands, paintedHoldable = nil, nil, nil, false
local function atlasPending() return type(im.pending) == 'function' and im.pending() end

local subscription = imgui.OnFrame(function() return not stopped end, function()
    local commands = pending
    if commands == nil or pendingFrame ~= currentFrame() then commands = frameCommands() end
    pending = nil
    local ok, result, widths = pcall(timed, 'ui:overlay/prepare', prepareNow, commands)
    prepared = ok and result or {}
    if not ok then log(result) end
    measuredWidths = ok and widths or measuredWidths
    paintedCommands = commands
    paintedHoldable = ok and (#prepared == 0 or prepared[1].backend == 'imgui') or false
end, function()
    local ok, err = pcall(timed, 'ui:overlay/paint', paintNow)
    if not ok then log(err) end
end)
subscription.HideCursor = true
subscription.LockPlayer = false
subscription.CanHold = function()
    if stopped or ownData == nil then return false end
    pending, pendingFrame = frameCommands(), currentFrame()
    return pending == paintedCommands and paintedHoldable and not atlasPending()
end
subscription.OnHold = function() pending = nil end

-- Registered after mimgui's handler (OnFrame above installed it), so this runs
-- after our own EndFrame: producers' windows land above the text streams we
-- paint, which is the order menus over HUD wants anyway.
-- A lost or reset device released every script's ImGui textures (the font
-- atlas); a stored frame's draw data still points at them. Forget them all:
-- a hold then has nothing to stand on and the producer renders afresh, and
-- the grace frame cannot paint one. Painting one crashed d3d9.dll on alt-tab.
local function forgetFrames() lastFrame = {}; ownData = nil end
addEventHandler('onD3DDeviceLost', forgetFrames)
addEventHandler('onD3DDeviceReset', forgetFrames)

local layoutOk, layoutM = pcall(require, 'akacross.window')
if not layoutOk or type(layoutM) ~= 'table' or not layoutM.globalEditing then layoutM = nil end
local bannerFont = nil
local BANNER = 'EDITING LAYOUT  -  drag to move, scroll to resize  -  Escape or /layout to finish'
local function paintBanner()
    if not bannerFont or not layoutM or not layoutM.globalEditing() then return end
    local sw = getScreenResolution()
    local w, h = renderGetFontDrawTextLength(bannerFont, BANNER), renderGetFontDrawHeight(bannerFont)
    local x, y = math.floor((sw - w) / 2), 10
    renderDrawBox(x - 12, y - 6, w + 24, h + 12, 0xE0141820)
    renderDrawBox(x - 12, y + h + 6, w + 24, 2, 0xFFF2B82E)
    renderFontDrawText(bannerFont, BANNER, x, y, 0xFFF2B82E)
end

addEventHandler('onD3DPresent', function()
    if stopped then return end
    local ok, err = pcall(timed, 'ui:overlay/composite', paintForeign)
    if not ok then log(err) end
    local okB, errB = pcall(paintBanner)
    if not okB then log(errB) end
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
    bannerFont = renderCreateFont('Arial', 10, 5)   -- 5 = FCR_BOLD + FCR_BORDER
    --[[
        /layout: every mod's on-screen elements move and resize at once - the
        same global layout edit each mod's Interface tab starts (akacross.window
        LAYOUT EDIT). This host only flips the switch and, while it is on,
        draws the banner: it is passive (no input), so Escape, /layout or a
        mod's Done button end it.
    ]]
    sampRegisterChatCommand('layout', function()
        if not layoutM then message('the layout edit needs akacross.window'); return end
        local on = not layoutM.globalEditing()
        layoutM.setEditing('global', on)
        message(on and 'Editing every mod\'s layout: drag to move, scroll to resize. Escape or /layout finishes.'
            or 'Layout edit finished.')
    end)
    wait(-1)
end

function onScriptTerminate(scr, quitGame)
    queue:remove(scr.id)
    windows:remove(scr.id)
    toasts:remove(scr.id)
    lastFrame[scr.id] = nil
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
