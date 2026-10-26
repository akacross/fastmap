--[[
    fastmap.gps.render_map - draws the route onto the map windows and,
    optionally, onto the road ahead in 3D.

    Not the game radar: FastMap stubs CHud::DrawRadar, which freezes
    vec2DRadarOrigin and m_radarRange (docs/RADAR_MEMORY.md, "The two radar
    statics are a trap"). MiniMap stands in for the radar and FastMap for the
    pause map. Projection is fastmap's, with the rotation hoisted out of the
    point loop (getGameRadarOrientation reaches CCamera through FFI). One
    AddPolyline per pass over a preallocated ImVec2 array: nothing allocated.
]]

local ffi = require('ffi')
local imgui = require('akacross.mimgui')

local M = { _VERSION = '0.1.3' }

local sin, cos, sqrt, floor, min, max = math.sin, math.cos, math.sqrt, math.floor, math.min, math.max

-- Resolved lazily, so the entry's require order stays free.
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

-- One world point to one screen point, the rotation resolved by the caller. A
-- plain function: the per-frame loops allocate nothing.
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
    Fill ptsBuf with the screen positions of route points [from, to], with an
    optional extra point spliced on at the head or tail (route.snapX/snapY,
    the player's projection onto the line, so the live leg is cut at the
    player, not at a vertex). -> count, and whether any point is inside the
    window (only to skip the draw entirely; the clip rect handles the rest).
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

    -- Written out three times: a helper closing over these would be a closure
    -- per call.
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

-- renderMapLayer(drawList, scrollX, scrollY, windowPos, name, route, cfg): from
-- fastmap.renderMap inside the map clip, after the gangzones and under every
-- blip.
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

    -- Rotation, resolved once; fastmap sets it around this call.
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

    -- The split point is the player's projection onto the line (snapX/snapY);
    -- before the first progress update the whole route is "ahead".
    local cursor = route.cursor
    local sx, sy = route.snapX, route.snapY

    -- The driven part first and dimmed, so the live leg wins where they overlap.
    if cfg.DimTravelled[0] and (cursor >= 1 or sx) then
        local n, inside = project(route, 0, cursor, scrollX, scrollY, windowPos, zoom, rot,
            winW, winH, nil, nil, sx, sy)
        if n >= 2 and inside then
            drawList:AddPolyline(ptsBuf, n, u32(cfg.RouteColor, cfg.TravelledAlpha[0]),
                false, thickness * 0.75)
        end
    end

    -- The live leg starts at cursor + 1, with the snap point spliced in as the
    -- head.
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

    -- The destination marker, from the last projected point.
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

-- A world point to the screen with two guards the game's helper lacks.
-- convert3DCoordsToScreenEx (CSprite::CalcScreenCoors) rejects only points at or
-- behind the camera plane; one slightly in front projects screen-widths away
-- (a 92-unit route drew a full-screen zig-zag). So: our own near-plane test in
-- world units, and a bound on the result - well outside the camera's (the
-- metre at your feet needs no ribbon), and one screen-width out.
local NEAR_CLIP = 8.0          -- world units in front of the camera
local SCREEN_SANITY = 1.25     -- reject a projection this many screen-widths out

-- Distance of a point along the camera's forward axis (negative: behind).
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

-- renderWorldRibbon(route, cfg, px, py, pz): from onD3DPresent with the native
-- render functions (it shows with no window open; the entry's hook gates on
-- chat, pause, scoreboard). Only the next Draw3DSegments segments within
-- Draw3DMaxDist.
function M.renderWorldRibbon(route, cfg, px, py, pz, offThreshold)
    if not route or route.n < 2 or not cfg.Draw3D[0] then return end

    -- Nothing painted while off the route: a route starts at the nearest road
    -- node, which from the aqueduct floor is the road above, and painted in 3D
    -- that reads as "drive up the wall". The map still shows the line, and the
    -- HUD says you are off route.
    if offThreshold and route.offDist > offThreshold then return end

    local maxSeg = cfg.Draw3DSegments[0]
    local maxDist = cfg.Draw3DMaxDist[0]
    local baseWidth = cfg.Draw3DWidth[0]
    local col = argb(cfg.RouteColor)
    local pts = route.pts

    -- From the player's projection onto the line, as the map layer.
    local first = route.cursor + 1
    local last = min(route.n - 1, first + maxSeg)

    -- The real camera (on foot metres from the player): every projection is
    -- relative to it.
    local okC, camX, camY, camZ = pcall(getActiveCameraCoordinates)
    local okA, atX, atY, atZ = pcall(getActiveCameraPointAt)
    if not okC or not okA or not camX or not atX then return end

    -- Nearer than the near plane: dropped (it would project to a runaway point).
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

        -- Lifted off the road (a screen line: the lift only moves where it
        -- projects).
        local lz = wz + 0.6
        local sx, sy
        if visible(wx, wy, lz) then
            sx, sy = project3D(wx, wy, lz)
        end
        if sx and prevX then
            -- Tapered with distance, like a painted road line.
            local w = baseWidth * (1.0 - (d / maxDist) * 0.6)
            if w < 0.8 then w = 0.8 end
            renderDrawLine(prevX, prevY, sx, sy, w, col)
        end
        prevX, prevY = sx, sy
    end
end

return M
