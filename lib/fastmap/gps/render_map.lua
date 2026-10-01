--[[
    autobind.gps.render_map - draws the route onto autobind's map windows and,
    optionally, onto the road ahead in 3D.

    Named render_map rather than the spec's render_radar because the stock GTA
    radar is deliberately not a target here. Enabling FastMap stubs out
    CHud::DrawRadar (fastmap.radar.hideGameRadar), which stops
    CRadar::DrawMap - and DrawMap is the only writer of vec2DRadarOrigin and
    m_radarRange, so both statics freeze at whatever they held at login. Any
    layer built on CRadar::TransformRealWorldPointToRadarSpace would be drawing
    against stale values for as long as it was visible. The full account is in
    docs/RADAR_MEMORY.md, "The two radar statics are a trap".

    What it targets instead is the pair autobind already substitutes for them:
    MiniMap stands in for the radar and FastMap for the pause map, which is the
    same split fastmapIcons uses to decide whether a SHORT_RANGE blip may draw.

    Projection is fastmap's own, reached through the two helpers it exports.
    The rotation is hoisted out of the point loop on purpose:
    convertGameCoordsToImGuiMapCoords calls getGameRadarOrientation, which
    calls into CCamera through FFI, and a 500-point route would make that call
    500 times per frame per window. Here it happens once.

    Drawing is one ImDrawList_AddPolyline per pass over a preallocated ImVec2
    array, so a frame that draws the route allocates nothing.
]]

local ffi = require('ffi')
local imgui = require('akacross.mimgui')

local M = { _VERSION = '0.1.2' }

local sin, cos, sqrt, floor, min, max = math.sin, math.cos, math.sqrt, math.floor, math.min, math.max

-- autobind.fastmap requires nothing from us, but we require it for the
-- projection. Resolved lazily anyway so the require order in the entry stays
-- free: by the time anything draws, every module is loaded.
local fastmapM
local function fastmap()
    fastmapM = fastmapM or require('fastmap.fastmap')
    return fastmapM
end

-- ---------------------------------------------------------------------------
-- Scratch
-- ---------------------------------------------------------------------------
local ptsCap = 0
local ptsBuf = nil          -- ImVec2[ptsCap], handed straight to AddPolyline
local colScratch = imgui.ImVec4(0, 0, 0, 1)

local function reserve(n)
    if ptsCap >= n then return end
    local cap = ptsCap > 0 and ptsCap or 256
    while cap < n do cap = cap * 2 end
    ptsBuf = ffi.new('ImVec2[?]', cap)
    ptsCap = cap
end

local function u32(colour, alpha)
    colScratch.x, colScratch.y, colScratch.z = colour.x, colour.y, colour.z
    colScratch.w = alpha or colour.w
    return imgui.GetColorU32Vec4(colScratch)
end

-- ARGB for the MoonLoader render* functions, which want 0xAARRGGBB.
local function argb(colour, alpha)
    local a = floor(((alpha or colour.w) * 255) + 0.5)
    local r = floor((colour.x * 255) + 0.5)
    local g = floor((colour.y * 255) + 0.5)
    local b = floor((colour.z * 255) + 0.5)
    if a < 0 then a = 0 elseif a > 255 then a = 255 end
    if r < 0 then r = 0 elseif r > 255 then r = 255 end
    if g < 0 then g = 0 elseif g > 255 then g = 255 end
    if b < 0 then b = 0 elseif b > 255 then b = 255 end
    return a * 0x1000000 + r * 0x10000 + g * 0x100 + b
end

-- ---------------------------------------------------------------------------
-- Map layer
-- ---------------------------------------------------------------------------

-- One world point to one screen point, through fastmap's projection with the
-- rotation already resolved by the caller. A plain function, not a closure, so
-- the per-frame point loops allocate nothing.
local function worldToScreen(conv, x, y, zoom, rot, ox, oy)
    local mx, my = conv(x, y, zoom)
    if rot.on then
        local relX, relY = mx - rot.cx, my - rot.cy
        mx = rot.cx + (relX * rot.cos - relY * rot.sin)
        my = rot.cy + (relX * rot.sin + relY * rot.cos)
    end
    return mx + ox, my + oy
end

--[[
    Fill ptsBuf with the screen positions of route points [from, to], optionally
    with an extra point spliced on at the head or the tail, and return how many
    were written plus whether any landed inside the window.

    The head/tail points are how the line gets cut at the player instead of at a
    vertex. After collinear pruning a straight run is ONE segment that can be
    hundreds of units long, so drawing the live leg from vertex `cursor` leaves
    the whole stretch already driven still painted in front of you. The caller
    passes route.snapX/snapY - the player's actual projection onto the line - as
    the head of the live leg and the tail of the travelled leg.

    The caller has already pushed a clip rect, so points off-window are handled
    by ImGui; the inside test only exists to skip the draw call entirely for a
    route nowhere near the current view, which is the normal case for the
    MiniMap on a cross-map route.
]]
local function project(route, from, to, scrollX, scrollY, windowPos, zoom, rot, winW, winH,
                       headX, headY, tailX, tailY)
    local conv = fastmap().convertGameToImGuiMapCoords
    if not conv then return 0, false end

    local n = (to - from + 1)
    if from > to then n = 0 end
    if headX then n = n + 1 end
    if tailX then n = n + 1 end
    if n < 2 then return 0, false end
    reserve(n)

    local pts = route.pts
    local ox, oy = windowPos.x - scrollX, windowPos.y - scrollY

    local anyInside = false
    local left, top = windowPos.x, windowPos.y
    local right, bottom = left + winW, top + winH

    -- Written out three times rather than through a `put` helper on purpose: a
    -- helper here would have to close over w/anyInside/ptsBuf, and a closure
    -- built per project() call is exactly the per-frame allocation this file
    -- exists to avoid.
    local w = 0
    if headX then
        local sx, sy = worldToScreen(conv, headX, headY, zoom, rot, ox, oy)
        local p = ptsBuf[w]; p.x, p.y = sx, sy; w = w + 1
        if sx >= left and sx <= right and sy >= top and sy <= bottom then anyInside = true end
    end
    for i = from, to do
        local sx, sy = worldToScreen(conv, pts[i * 3], pts[i * 3 + 1], zoom, rot, ox, oy)
        local p = ptsBuf[w]; p.x, p.y = sx, sy; w = w + 1
        if not anyInside and sx >= left and sx <= right and sy >= top and sy <= bottom then
            anyInside = true
        end
    end
    if tailX then
        local sx, sy = worldToScreen(conv, tailX, tailY, zoom, rot, ox, oy)
        local p = ptsBuf[w]; p.x, p.y = sx, sy; w = w + 1
        if not anyInside and sx >= left and sx <= right and sy >= top and sy <= bottom then
            anyInside = true
        end
    end

    return w, anyInside
end

--[[
    renderMapLayer(drawList, scrollX, scrollY, windowPos, name, route, cfg)

    Called from fastmap.renderMap, inside the map clip rect and after the
    gangzone pass, so the route sits over the tiles and the zones but under
    every blip - a shop icon you are navigating to must never end up beneath
    the line pointing at it.
]]
function M.renderMapLayer(drawList, scrollX, scrollY, windowPos, name, route, cfg)
    if not route or route.n < 2 then return end
    if name == 'MiniMap' then
        if not cfg.DrawMiniMap[0] then return end
    else
        if not cfg.DrawFastMap[0] then return end
    end

    local mapData = customMapData and customMapData[name]
    if not mapData then return end
    local zoom = mapData.zoom[0]
    local winW = mapData.childSize.x
    local winH = mapData.childSize.y

    -- Rotation, resolved once. fastmap sets this before it calls us and clears
    -- it afterwards, so reading it here is reading the live frame's state.
    local rot = { on = false, cx = 0, cy = 0, cos = 1, sin = 0 }
    local fm = fastmap()
    if fm.mapRotation then
        local on, cx, cy = fm.mapRotation()
        if on and cx and cy then
            local ang = fm.getGameRadarOrientation and fm.getGameRadarOrientation() or 0
            local mcx, mcy = fm.convertGameToImGuiMapCoords(cx, cy, zoom)
            rot.on, rot.cx, rot.cy = true, mcx, mcy
            rot.cos, rot.sin = cos(ang), sin(ang)
        end
    end

    local thickness = (name == 'MiniMap') and cfg.MiniMapThickness[0] or cfg.FastMapThickness[0]
    local outline = cfg.OutlineWidth[0]
    local colMain = u32(cfg.RouteColor)
    local colOutline = u32(cfg.RouteOutlineColor)

    -- The split point is the player's projection onto the line, not vertex
    -- `cursor`: pruning turns a long straight into a single segment, so
    -- splitting at its first vertex leaves everything already driven still
    -- drawn ahead of you. updateProgress publishes the projection as
    -- snapX/snapY; before the first progress update there is none, and the
    -- whole route is "ahead".
    local cursor = route.cursor
    local sx, sy = route.snapX, route.snapY

    -- The already-driven part is drawn dimmed and first, so the live leg wins
    -- wherever the two overlap (a route that doubles back on itself).
    if cfg.DimTravelled[0] and (cursor >= 1 or sx) then
        local n, inside = project(route, 0, cursor, scrollX, scrollY, windowPos, zoom, rot,
            winW, winH, nil, nil, sx, sy)
        if n >= 2 and inside then
            drawList:AddPolyline(ptsBuf, n, u32(cfg.RouteColor, cfg.TravelledAlpha[0]),
                false, thickness * 0.75)
        end
    end

    -- The live leg runs from the player forward. Starting the vertex range at
    -- cursor + 1 and splicing the snap point in as the head is what actually
    -- cuts the line off where you are.
    local n, inside
    if sx then
        n, inside = project(route, cursor + 1, route.n - 1,
            scrollX, scrollY, windowPos, zoom, rot, winW, winH, sx, sy)
    else
        n, inside = project(route, 0, route.n - 1,
            scrollX, scrollY, windowPos, zoom, rot, winW, winH)
    end
    if n >= 2 and inside then
        if outline > 0 then
            drawList:AddPolyline(ptsBuf, n, colOutline, false, thickness + outline * 2)
        end
        drawList:AddPolyline(ptsBuf, n, colMain, false, thickness)
    end

    -- Destination marker. Drawn from the last projected point so it cannot
    -- disagree with the end of the line by a rounding error.
    if cfg.DrawDestMarker[0] and n >= 2 then
        local p = ptsBuf[n - 1]
        local r = thickness * 2.2
        drawList:AddCircleFilled(imgui.ImVec2(p.x, p.y), r + outline, colOutline, 12)
        drawList:AddCircleFilled(imgui.ImVec2(p.x, p.y), r, colMain, 12)
    end
end

-- ---------------------------------------------------------------------------
-- 3D ribbon
-- ---------------------------------------------------------------------------

--[[
    Projecting a world point to the screen, with the two guards that the
    game's own helper does not give you.

    convert3DCoordsToScreenEx reports whether the point made it to the screen,
    which sounds like enough and is not. Underneath is CSprite::CalcScreenCoors,
    which only rejects a point once it is at or behind the camera plane -
    anything even slightly in front is "valid" and projects to a coordinate
    that grows without bound as it approaches that plane. On foot the camera
    sits two or three units behind the player, so a route point beside them is
    routinely a unit or two from the plane, and its projection lands hundreds
    of screen-widths away.

    That is what produced a reported zig-zag spanning the whole screen for a
    route only 92 units long: the line itself was fine, three of its points
    were simply projecting to nonsense.

    So: a near-plane test of our own against the real camera, in world units,
    and a sanity bound on the result. M.nearPlaneDistance is the pure part and
    is unit-tested; the rest needs a live camera.
]]
--[[
    Both of these were too generous on the first attempt and the zig-zag came
    back. A point 3.1 units in front of the camera and ten to the side still
    projects three or four screen-widths out, which a 4.0 sanity bound happily
    let through - so the runaway segments were merely rarer, not gone.

    A nav ribbon painted on the ground has nothing useful to say about the
    metre in front of your feet anyway, so the near clip can afford to be well
    outside the camera's own, and anything projecting past one screen-width is
    off the edge and not worth a draw call.
]]
local NEAR_CLIP = 8.0          -- world units in front of the camera
local SCREEN_SANITY = 1.25     -- reject a projection this many screen-widths out

-- Distance of a point along the camera's forward axis. Negative is behind.
-- Pure geometry, exposed for the tests.
function M.nearPlaneDistance(px, py, pz, camX, camY, camZ, atX, atY, atZ)
    local fx, fy, fz = atX - camX, atY - camY, atZ - camZ
    local fl = sqrt(fx * fx + fy * fy + fz * fz)
    if fl < 0.0001 then return 0 end
    fx, fy, fz = fx / fl, fy / fl, fz / fl
    return (px - camX) * fx + (py - camY) * fy + (pz - camZ) * fz
end

local hasEx = nil
local function project3D(x, y, z)
    if hasEx == nil then
        hasEx = type(convert3DCoordsToScreenEx) == 'function'
    end
    local sx, sy
    if hasEx then
        local ok, res, rx, ry = pcall(convert3DCoordsToScreenEx, x, y, z, true, true)
        if not ok or not res then return nil end
        sx, sy = rx, ry
    else
        local ok, rx, ry = pcall(convert3DCoordsToScreen, x, y, z)
        if not ok then return nil end
        sx, sy = rx, ry
    end
    -- NaN and the runaway coordinates described above.
    if sx ~= sx or sy ~= sy then return nil end
    local w, h = 1920, 1080
    local okr, rw, rh = pcall(getScreenResolution)
    if okr and rw and rw > 0 then w, h = rw, rh end
    local limX, limY = w * SCREEN_SANITY, h * SCREEN_SANITY
    if sx < -limX or sx > limX or sy < -limY or sy > limY then return nil end
    return sx, sy
end

--[[
    renderWorldRibbon(route, cfg, px, py, pz)

    Drawn from onD3DPresent with the MoonLoader render functions, not through
    ImGui: it has to appear whether or not any autobind window is open, and the
    entry's onD3DPresent hook already gates on chat, pause and the scoreboard.

    Only the next Draw3DSegments segments and only within Draw3DMaxDist, which
    is what keeps this from turning into a projection of the whole route.
]]
function M.renderWorldRibbon(route, cfg, px, py, pz, offThreshold)
    if not route or route.n < 2 or not cfg.Draw3D[0] then return end

    --[[
        Nothing is painted while you are off the route, and this is the whole
        reason the argument exists.

        A route can only ever start at the nearest road node. Park somewhere
        with no road at your level - the floor of the Los Santos aqueduct, a
        verge, a car park - and the nearest node is up on the road above, so
        the line legitimately begins up there. Painted on the world in 3D that
        reads as an instruction: reported live as "it is making me go up the
        side of a wall in the highway", with the car sixty-odd units below the
        road the route starts on.

        The router cannot invent a road that is not in the node data, so the
        honest thing is to stop drawing a world-space instruction that cannot
        be followed. The map layers keep drawing it, because a line on a map
        showing where the route runs is information rather than a command, and
        the HUD says you are off route.
    ]]
    if offThreshold and route.offDist > offThreshold then return end

    local maxSeg = cfg.Draw3DSegments[0]
    local maxDist = cfg.Draw3DMaxDist[0]
    local baseWidth = cfg.Draw3DWidth[0]
    local col = argb(cfg.RouteColor)
    local pts = route.pts

    -- Same split as the map layer: start at the player's projection onto the
    -- line, not at the vertex behind them, or a long straight paints the
    -- stretch already driven back down the road behind the car.
    local first = route.cursor + 1
    local last = min(route.n - 1, first + maxSeg)

    -- The real camera, not the player. On foot they are metres apart, and it
    -- is the camera every projection is relative to.
    local okC, camX, camY, camZ = pcall(getActiveCameraCoordinates)
    local okA, atX, atY, atZ = pcall(getActiveCameraPointAt)
    if not okC or not okA or not camX or not atX then return end

    -- A point nearer the camera than the near plane projects to a runaway
    -- coordinate rather than being rejected, so it is dropped here instead.
    local function visible(x, y, z)
        return M.nearPlaneDistance(x, y, z, camX, camY, camZ, atX, atY, atZ) >= NEAR_CLIP
    end

    local prevX, prevY = nil, nil
    if route.snapX then
        local sz = (route.snapZ or pz) + 0.6
        if visible(route.snapX, route.snapY, sz) then
            prevX, prevY = project3D(route.snapX, route.snapY, sz)
        end
    else
        first = route.cursor
    end

    for i = first, last do
        local wx, wy, wz = pts[i * 3], pts[i * 3 + 1], pts[i * 3 + 2]
        local dx, dy = wx - px, wy - py
        local d = sqrt(dx * dx + dy * dy)
        if d > maxDist then break end

        -- Lifted off the road so it is not z-fought into the tarmac. This is a
        -- 2D screen line, so the lift only affects where it projects.
        local lz = wz + 0.6
        local sx, sy
        if visible(wx, wy, lz) then
            sx, sy = project3D(wx, wy, lz)
        end
        if sx and prevX then
            -- Taper with distance so the near end reads as wider, the way a
            -- painted line on the road would.
            local w = baseWidth * (1.0 - (d / maxDist) * 0.6)
            if w < 0.8 then w = 0.8 end
            renderDrawLine(prevX, prevY, sx, sy, w, col)
        end
        prevX, prevY = sx, sy
    end
end

return M
