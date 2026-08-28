--[[
    autobind.fastmap - FastMap/MiniMap subsystem split out of autobind.lua.
    Loaded with require() into the same Lua state as the main script.

    De-globalized: every function here is module-local; the entry reaches
    the public surface through the returned M table (renderMap,
    fastmapIconSizesUpdate). Shared map state (customMapData, FastMap,
    baseSize, menu, imguiTextures, ...) still lives in the entry as globals
    and is read at call time.

    `imgui` is NOT one of those. Under autobind it was: autobind.lua:759 does
    `_G[dep.var] = mod`, so every dependency was a global and this file's 193
    bare `imgui` reads resolved. The standalone entry binds it as a local
    instead, and this file arrived here as a pure rename - so it must require
    mimgui itself. Requiring it at the top is safe (a leaf, and a cache hit by
    the time this module loads), and it is what fastmap.settings already does.
]]

local ffi = require('ffi')
local imgui = require('mimgui')

local M = { _VERSION = '0.3.0' }

-- autobind.capture loads after this module in the entry sequence, so it
-- can't be top-required here; resolved on first use (a cache hit - the
-- gangzone overlay only draws long after all modules are loaded)
local captureM
local function capture()
    captureM = captureM or require('fastmap.capture')
    return captureM
end

-- autobind.gps requires this module back (for the projection helpers exported
-- at the bottom), so it cannot be top-required here either. Same lazy resolve.
local gpsM
local function gps()
    gpsM = gpsM or require('fastmap.gps')
    return gpsM
end

-- MiniMap rotate-with-camera state, set per frame by renderMap and read by
-- the coordinate/render helpers below. Module-owned; not visible outside.
local currentMapRotationEnabled = false
local currentMapRotationCenterX, currentMapRotationCenterY = nil, nil

ffi.cdef[[
    typedef int int32_t;

    typedef struct { float x, y, z; } CVector;
    typedef struct { uint8_t r, g, b, a; } CRGBA;
    typedef uint32_t eBlipColour;
    typedef int8_t   eRadarSprite;

    struct tRadarTrace {
        eBlipColour m_nColour; 
        uint32_t    m_nEntityHandle;
        CVector     m_vPosition;
        uint16_t    m_nCounter;
        float       m_fSphereRadius;
        uint16_t    m_nBlipSize;
        union {
            struct CEntryExit* m_pEntryExit;
            uint32_t           m_EntryExitPoolInd;
        };
        eRadarSprite m_nBlipSprite;
        uint8_t      m_Flags1;
        uint8_t      m_Flags2;
        uint8_t      _pad0;
    };

    struct stGangzone {
		float fPosition[4];
		uint32_t dwColor;
		uint32_t dwAltColor;
	};

	struct stGangzonePool {
		struct stGangzone *pGangzone[1024];
		int iIsListed[1024];
	};

    struct stCheckpoint {
        uint16_t    m_Type;
        bool        m_IsUsed;
        bool        m_RotFlag;
        int32_t     m_ID;
        CRGBA       m_Colour;
        uint16_t    m_PulsePeriod;
        int16_t     m_RotateRate;
        CVector     m_Pos;
        CVector     m_Fwd;
        float       m_PulseFraction;
        float       m_Size;
        float       m_DistToCam2D;
        float       m_MultiSize;
    };
]]

local checkpointsBase = ffi.cast("struct stCheckpoint*", 0xC7F158)
local function getCheckpoint(index) 
    if index >= 0 and index < 32 then 
        return checkpointsBase[index]
    end 
end

local ICONS_ATLAS = {
    -- 4096x128, not the original 4094x68: both dims must be power-of-two or
    -- D3D9 decompresses+rescales the mipmapped texture at load (that rescale
    -- cost 73ms create at 4096x68 vs ~4ms for the POT maps). sa_map_icons
    -- .dds and its .png fallback are both padded to 4096x128 (icons stay at
    -- top-left, x<=4091, y<=65). UVs are x/W, y/H, so these must equal the
    -- loaded texture's dimensions for either file.
    atlas_sizes = { { 4096, 128 } },
    cell_size = { 64, 64 },
    padding = 2,
    first_id = 2,
}

-- The compass is the one entry in `sizes` that is NOT map content. Its four
-- points sit at +/-999999 world units, so calculateEdgeOfScreen pins them to
-- the window edge at every zoom - the marker names a screen direction and never
-- marks a place on the map. Scaling it with the map zoom therefore shrinks a
-- fixed screen label for no reason, and it shrinks past the label it contains:
-- AddText draws at the font's own size and does not scale with the map, so at
-- minimum zoom the box came out ~6px around a ~10px glyph, while at maximum
-- zoom it was a comfortable ~36px. Pinned to the zoom that produced the latter.
--
-- FastMap only: MiniMap has no wheel zoom (fastmapZoomAndDrag returns early for
-- it) and nothing else moves its zoom, so its compass is already a fixed screen
-- size and pinning it here would do nothing but resize it. If the MiniMap ever
-- gains a zoom control, it needs this too.
local COMPASS_REFERENCE_ZOOM = 3.0

local function fastmapIconSizesUpdate(mapName)
    local mapData = customMapData[mapName]
    for key, value in pairs(mapData.sizes) do
        local zoom = mapData.zoom[0]
        if key == "Compass" and mapName == "FastMap" then
            zoom = COMPASS_REFERENCE_ZOOM
        end
        -- Overall scale AND the per-marker sizes are per map now. Both lookups
        -- are guarded so a settings file written before the split existed falls
        -- back to the old shared values instead of erroring.
        local scale, sizes = FastMap.IconScale[0], FastMap.IconSizes
        if mapName == "MiniMap" then
            if FastMap.MiniMapIconScale then scale = FastMap.MiniMapIconScale[0] end
            if FastMap.MiniMapIconSizes then sizes = FastMap.MiniMapIconSizes end
        end
        value[0] = sizes[key][0] * (zoom * scale)
    end
end

local function ImRotate(vec, cos_a, sin_a)
    return imgui.ImVec2(
        vec.x * cos_a - vec.y * sin_a,
        vec.x * sin_a + vec.y * cos_a
    )
end

local CCamera = ffi.cast("void*", 0xB6F028)
local Find3rdPersonCamTargetVector = ffi.cast(
    "void (__thiscall*)(void*, float, float, float, float, float*, float*)",
    0x514970
)

local scratch_cam   = ffi.new("float[3]")
local scratch_point = ffi.new("float[3]")
local scratch_src   = ffi.new("float[3]")

local function getPointAtAndCamera(range)
    -- The CCamera routine (0x514970) reads live camera state and faults if
    -- called before the player/world exists (connect or spawn screen), or on
    -- the moondev desktop runtime where calling game functions by address is
    -- fatal (the address region is zero-filled).
    if MOONDEV or not doesCharExist(PLAYER_PED) then
        return 0, 0, 0, 0, 0, 0
    end
    Find3rdPersonCamTargetVector(
        CCamera,
        range or 15.0,
        scratch_src[0], scratch_src[1], scratch_src[2],
        scratch_cam,
        scratch_point
    )
    return scratch_point[0], scratch_point[1], scratch_point[2],
           scratch_cam[0],   scratch_cam[1],   scratch_cam[2]
end

local function getGameRadarOrientation()
    if not doesCharExist(PLAYER_PED) then
        return 0 -- no rotation offset until the player has spawned
    end
    local targetCamX, targetCamY, targetCamZ, camCoordX, camCoordY, camCoordZ = getPointAtAndCamera()
    local angle = getHeadingFromVector2d(targetCamX - camCoordX, targetCamY - camCoordY)
    local rad = math.rad(angle)
    if rad < -math.pi then
        rad = rad + 2 * math.pi
    elseif rad > math.pi then
        rad = rad - 2 * math.pi
    end
    return rad
end
  
local function convertGameToImGuiMapCoords(gameX, gameY, zoom)
    local tileGridSize = baseSize[0] * 12 * zoom
    local margin = tileGridSize * (mapOuterMarginSizeInTiles / 12)
    
    local normalizedX = (gameX + 3000) / 6000
    local normalizedY = (gameY + 3000) / 6000
    
    local mapX = margin + normalizedX * tileGridSize
    local mapY = margin + (1 - normalizedY) * tileGridSize
    
    return mapX, mapY
end

local function convertGameCoordsToImGuiMapCoords(gameX, gameY, centerX, centerY, zoom)
    local mapX, mapY = convertGameToImGuiMapCoords(gameX, gameY, zoom)

    local cx, cy = centerX, centerY
    if (cx == nil or cy == nil) and currentMapRotationEnabled and currentMapRotationCenterX ~= nil and currentMapRotationCenterY ~= nil then
        cx, cy = currentMapRotationCenterX, currentMapRotationCenterY
    end

    if currentMapRotationEnabled and cx ~= nil and cy ~= nil then
        local centerMapX, centerMapY = convertGameToImGuiMapCoords(cx, cy, zoom)

        local relX = mapX - centerMapX
        local relY = mapY - centerMapY

        local ang = getGameRadarOrientation()
        local cos_a = math.cos(ang)
        local sin_a = math.sin(ang)
        local rotated = ImRotate(imgui.ImVec2(relX, relY), cos_a, sin_a)

        return centerMapX + rotated.x, centerMapY + rotated.y
    end

    return mapX, mapY
end

local function convertImGuiMapCoordsToGameCoords(x, y, scrollX, scrollY, windowPos, zoom, contentOffset)
    local mapX = x + scrollX - windowPos.x
    local mapY = y + scrollY - windowPos.y
    if contentOffset then
        mapX = mapX - contentOffset.x
        mapY = mapY - contentOffset.y
    end

    local tileGridSize = baseSize[0] * 12 * zoom
    local margin = tileGridSize * (mapOuterMarginSizeInTiles / 12)

    local normX = (mapX - margin) / tileGridSize
    local normY = 1 - (mapY - margin) / tileGridSize

    if normX < 0 then normX = 0 elseif normX > 1 then normX = 1 end
    if normY < 0 then normY = 0 elseif normY > 1 then normY = 1 end

    local gameX = normX * 6000 - 3000
    local gameY = normY * 6000 - 3000
    return gameX, gameY
end

local function calculateEdgeOfScreen(windowPos, half, screenX, screenY)
    local winLeft = windowPos.x
    local winTop = windowPos.y
    local winRight = winLeft + imgui.GetWindowWidth()
    local winBottom = winTop + imgui.GetWindowHeight()
    local centerX = screenX + half
    local centerY = screenY + half
    local inside = centerX - half >= winLeft and centerX + half <= winRight and centerY - half >= winTop and centerY + half <= winBottom
    if not inside then
        local cx = (winLeft + winRight) / 2
        local cy = (winTop + winBottom) / 2
        local dx = centerX - cx
        local dy = centerY - cy
        if not (dx == 0 and dy == 0) then
            local tx = math.huge
            if dx > 0 then tx = (winRight - cx) / dx elseif dx < 0 then tx = (winLeft - cx) / dx end
            local ty = math.huge
            if dy > 0 then ty = (winBottom - cy) / dy elseif dy < 0 then ty = (winTop - cy) / dy end
            local candYatTx = cy + tx * dy
            local candXatTy = cx + ty * dx
            local hitX = tx ~= math.huge and candYatTx >= winTop and candYatTx <= winBottom
            local hitY = ty ~= math.huge and candXatTy >= winLeft and candXatTy <= winRight
            local ix, iy
            if hitX and (not hitY or tx < ty) then
                ix = (dx > 0) and (winRight - half) or (winLeft + half)
                iy = candYatTx
                if iy < winTop + half then iy = winTop + half end
                if iy > winBottom - half then iy = winBottom - half end
            elseif hitY then
                iy = (dy > 0) and (winBottom - half) or (winTop + half)
                ix = candXatTy
                if ix < winLeft + half then ix = winLeft + half end
                if ix > winRight - half then ix = winRight - half end
            else
                ix = math.max(winLeft + half, math.min(centerX, winRight - half))
                iy = math.max(winTop + half, math.min(centerY, winBottom - half))
            end
            screenX = ix - half
            screenY = iy - half
            return screenX, screenY
        end
    end 
    return screenX, screenY
end

-- Returns the scroll it just asked ImGui for, or nil when it changed nothing.
-- The caller MUST draw from that value rather than from imgui.GetScrollX():
-- SetScrollX only sets a scroll TARGET, applied at the next BeginChild, so
-- GetScrollX keeps reporting the outgoing scroll for the rest of this frame.
-- Pairing this frame's new zoom with last frame's scroll is a full-blown
-- teleport, not a rounding error - the margin is 34 tiles on every side, so
-- the scroll needed to sit over Los Santos is ~20000 content px, and rescaling
-- the content under it by the 1.12 wheel step moves the view centre roughly
-- 2500 world units. Zooming out threw the view past the east edge of the map
-- into open ocean; zooming in threw it north-west over San Fierro. One frame
-- each, which is why it read as a random flicker rather than a broken zoom.
local function fastmapZoomAndDrag(name)
    if name == "MiniMap" then return end

    local mapData = customMapData[name]
    local pendingScrollX, pendingScrollY
    if imgui.IsWindowHovered() then
        local wheel = imgui.GetIO().MouseWheel
        if wheel ~= 0 then
            local windowPos = imgui.GetWindowPos()
            local curScrollX = imgui.GetScrollX()
            local curScrollY = imgui.GetScrollY()
            local contentOffset = imgui.GetCursorPos()
            local anchorX = mousePos.x - windowPos.x - contentOffset.x
            local anchorY = mousePos.y - windowPos.y - contentOffset.y

            mapData.zoomAnchorCursorX = anchorX
            mapData.zoomAnchorCursorY = anchorY
            mapData.zoomAnchorWorldX, mapData.zoomAnchorWorldY = convertImGuiMapCoordsToGameCoords(
                mousePos.x, mousePos.y,
                curScrollX, curScrollY,
                windowPos,
                mapData.zoom[0],
                contentOffset
            )

            local wheelStep = wheel > 0 and 1 or -1
            local factor = math.pow(1.12, wheelStep)
            local target = mapData.zoom[0] * factor
            if target < mapData.minZoom[0] then target = mapData.minZoom[0] end
            if target > mapData.maxZoom[0] then target = mapData.maxZoom[0] end

            -- Apply zoom immediately and preserve the map point under cursor
            mapData.zoom[0] = target
            local anchorContentX, anchorContentY = convertGameCoordsToImGuiMapCoords(
                mapData.zoomAnchorWorldX,
                mapData.zoomAnchorWorldY,
                nil, nil,
                mapData.zoom[0]
            )
            local newScrollX = anchorContentX - mapData.zoomAnchorCursorX
            local newScrollY = anchorContentY - mapData.zoomAnchorCursorY

            local winW = imgui.GetWindowWidth()
            local winH = imgui.GetWindowHeight()
            local totalTiles = 12 + 2 * mapOuterMarginSizeInTiles
            local newContentWidth = (baseSize[0] * mapData.zoom[0]) * totalTiles
            local maxScrollX = math.max(0, newContentWidth - winW)
            local maxScrollY = math.max(0, newContentWidth - winH)
            if newScrollX < 0 then newScrollX = 0 elseif newScrollX > maxScrollX then newScrollX = maxScrollX end
            if newScrollY < 0 then newScrollY = 0 elseif newScrollY > maxScrollY then newScrollY = maxScrollY end

            imgui.SetScrollX(newScrollX)
            imgui.SetScrollY(newScrollY)
            pendingScrollX, pendingScrollY = newScrollX, newScrollY
            fastmapIconSizesUpdate(name)
        end

        if imgui.IsMouseDown(0) then
            menu.FastMap.dragging[0] = false
            if not isDragging[0] then
                isDragging[0] = true
                lastMouseX[0] = mousePos.x
                lastMouseY[0] = mousePos.y
            else
                local deltaX = mousePos.x - lastMouseX[0]
                local deltaY = mousePos.y - lastMouseY[0]
            
                -- Off the pending scroll when the wheel also moved this frame,
                -- for the same reason: GetScrollX would hand back the scroll
                -- the zoom above has already superseded.
                local sx = (pendingScrollX or imgui.GetScrollX()) - deltaX
                local sy = (pendingScrollY or imgui.GetScrollY()) - deltaY
                local contentWidth = (baseSize[0] * mapData.zoom[0]) * (12 + 2 * mapOuterMarginSizeInTiles)
                local maxScrollX = math.max(0, contentWidth - imgui.GetWindowWidth())
                local maxScrollY = math.max(0, contentWidth - imgui.GetWindowHeight())
                if sx < 0 then sx = 0 elseif sx > maxScrollX then sx = maxScrollX end
                if sy < 0 then sy = 0 elseif sy > maxScrollY then sy = maxScrollY end
                imgui.SetScrollX(sx)
                imgui.SetScrollY(sy)
                pendingScrollX, pendingScrollY = sx, sy

                lastMouseX[0] = mousePos.x
                lastMouseY[0] = mousePos.y
            end
        else
            isDragging[0] = false
            imgui_funcs.resetCurrentWindowDragging()
            menu.FastMap.dragging[0] = true
        end
    end
    return pendingScrollX, pendingScrollY
end

local centerToMapPosition = function(mapX, mapY, name)
    local winSize = imgui.GetWindowSize()
            
    local scrollX = mapX - (winSize.x / 2)
    local scrollY = mapY - (winSize.y / 2)
            
    local contentWidth = (baseSize[0] * customMapData[name].zoom[0]) * (12 + 2 * mapOuterMarginSizeInTiles)
    local maxScrollX = math.max(0, contentWidth - winSize.x)
    local maxScrollY = math.max(0, contentWidth - winSize.y)
    if scrollX < 0 then scrollX = 0 elseif scrollX > maxScrollX then scrollX = maxScrollX end
    if scrollY < 0 then scrollY = 0 elseif scrollY > maxScrollY then scrollY = maxScrollY end
    imgui.SetScrollX(scrollX)
    imgui.SetScrollY(scrollY)
    -- Handed back for the same reason fastmapZoomAndDrag hands its value back:
    -- this only takes effect at the next BeginChild. The MiniMap re-centres
    -- every single frame, so drawing from GetScrollX left it permanently one
    -- frame behind the player.
    return scrollX, scrollY
end

local function fastmapCenterOnPlayer(mapX, mapY, name)
    if name == "FastMap" and not centerPlayerOnMap[0] then
        centerPlayerOnMap[0] = true
        return centerToMapPosition(mapX, mapY, name)
    elseif name == "MiniMap" then
        return centerToMapPosition(mapX, mapY, name)
    end
end

local function setWayPointOnMap(scrollX, scrollY, windowPos, name)
    if name == "MiniMap" then return end
    local mapData = customMapData[name]
    if imgui.IsMouseClicked(1, false) then
        FastMap.Waypoint[0] = not FastMap.Waypoint[0]
        if FastMap.Waypoint[0] then
            local contentOffset = imgui.GetCursorPos()
            local x, y = convertImGuiMapCoordsToGameCoords(mousePos.x, mousePos.y, scrollX, scrollY, windowPos, mapData.zoom[0], contentOffset)
            FastMap.WaypointPos.x = x
            FastMap.WaypointPos.y = y
            placeWaypoint(x, y, 0)
        else
            removeWaypoint()
        end
    end
end

local function fastmapRenderMap(drawList, scrollX, scrollY, windowPos, name)
    if getActiveInterior() ~= 0 and name == "MiniMap" then
        return
    end

    -- on-demand: the HD map only loads once the toggle actually needs it
    waitAndLoadTexture(FastMap.UseHD[0] and "mapHD" or "map")

    local texture = imguiTextures[FastMap.UseHD[0] and "mapHD" or "map"]
    if not texture then
        return
    end

    local mapData = customMapData[name]
    local rows, cols = 12, 12
    local atlas_w = cols * baseSize[0]
    local atlas_h = rows * baseSize[0]
    local tSize = baseSize[0] * mapData.zoom[0]
    local M = mapOuterMarginSizeInTiles
    local totalTiles = 12 + 2 * M
    local cp0 = imgui.GetCursorPos()
    if currentMapRotationEnabled then
        if drawList and drawList.AddImageQuad ~= nil then
            local winSize = imgui.GetWindowSize()
            local rx_min = math.max(0, math.floor((scrollX - cp0.x) / tSize) - 2)
            local ry_min = math.max(0, math.floor((scrollY - cp0.y) / tSize) - 2)
            local rx_max = math.min(totalTiles - 1, math.floor((scrollX + winSize.x - cp0.x) / tSize) + 2)
            local ry_max = math.min(totalTiles - 1, math.floor((scrollY + winSize.y - cp0.y) / tSize) + 2)

            local pivotMapX, pivotMapY = convertGameToImGuiMapCoords(currentMapRotationCenterX, currentMapRotationCenterY, mapData.zoom[0])
            local px = pivotMapX - scrollX + windowPos.x
            local py = pivotMapY - scrollY + windowPos.y
            local ang = getGameRadarOrientation()
            local cos_a = math.cos(ang)
            local sin_a = math.sin(ang)
            local function rotpt(x, y)
                local dx = x - px
                local dy = y - py
                return px + dx * cos_a - dy * sin_a, py + dx * sin_a + dy * cos_a
            end

            for ry = ry_min, ry_max do
                for rx = rx_min, rx_max do
                    local x0 = cp0.x + rx * tSize
                    local y0 = cp0.y + ry * tSize
                    local x1 = x0 + tSize
                    local y1 = y0 + tSize

                    local s1x = x0 - scrollX + windowPos.x
                    local s1y = y0 - scrollY + windowPos.y
                    local s2x = x1 - scrollX + windowPos.x
                    local s2y = y0 - scrollY + windowPos.y
                    local s3x = x1 - scrollX + windowPos.x
                    local s3y = y1 - scrollY + windowPos.y
                    local s4x = x0 - scrollX + windowPos.x
                    local s4y = y1 - scrollY + windowPos.y

                    local p1x, p1y = rotpt(s1x, s1y)
                    local p2x, p2y = rotpt(s2x, s2y)
                    local p3x, p3y = rotpt(s3x, s3y)
                    local p4x, p4y = rotpt(s4x, s4y)

                    if rx >= M and rx < M + 12 and ry >= M and ry < M + 12 then
                        local c = rx - M
                        local r = ry - M
                        local u0 = (c * baseSize[0]) / atlas_w
                        local v0 = (r * baseSize[0]) / atlas_h
                        local u1 = ((c + 1) * baseSize[0]) / atlas_w
                        local v1 = ((r + 1) * baseSize[0]) / atlas_h
                        drawList:AddImageQuad(
                            texture,
                            imgui.ImVec2(p1x, p1y),
                            imgui.ImVec2(p2x, p2y),
                            imgui.ImVec2(p3x, p3y),
                            imgui.ImVec2(p4x, p4y),
                            imgui.ImVec2(u0, v0),
                            imgui.ImVec2(u1, v0),
                            imgui.ImVec2(u1, v1),
                            imgui.ImVec2(u0, v1)
                        )
                    else
                        drawList:AddImageQuad(
                            texture,
                            imgui.ImVec2(p1x, p1y),
                            imgui.ImVec2(p2x, p2y),
                            imgui.ImVec2(p3x, p3y),
                            imgui.ImVec2(p4x, p4y),
                            imgui.ImVec2(fastmapOceanOffsets.x, fastmapOceanOffsets.y),
                            imgui.ImVec2(fastmapOceanOffsets.z, fastmapOceanOffsets.y),
                            imgui.ImVec2(fastmapOceanOffsets.z, fastmapOceanOffsets.w),
                            imgui.ImVec2(fastmapOceanOffsets.x, fastmapOceanOffsets.w)
                        )
                    end
                end
            end
            return
        end
    end
    do
        -- Draw tiles through the DRAWLIST, not imgui.Image widgets: this is
        -- the non-rotated path (FastMap + FixedNorth MiniMap), and it used
        -- to submit up to 144 full widgets per frame. ImGui 1.92 made
        -- per-item overhead much higher and its item layout snaps tile
        -- positions per frame (the "map jitter" after the 1.72->1.92 mimgui
        -- upgrade). AddImage draws at exact float screen coords - same math
        -- the rotated AddImageQuad branch above already uses - so it's both
        -- cheaper and stable. Scroll extent still comes from the Dummy in
        -- renderMap, so dropping the widgets doesn't shrink the region.
        local winSize = imgui.GetWindowSize()
        local rx_min = math.max(0, math.floor((scrollX - cp0.x) / tSize))
        local ry_min = math.max(0, math.floor((scrollY - cp0.y) / tSize))
        local rx_max = math.min(totalTiles - 1, math.floor((scrollX + winSize.x - cp0.x) / tSize))
        local ry_max = math.min(totalTiles - 1, math.floor((scrollY + winSize.y - cp0.y) / tSize))
        for ry = ry_min, ry_max do
            for rx = rx_min, rx_max do
                local sx0 = (cp0.x + rx * tSize) - scrollX + windowPos.x
                local sy0 = (cp0.y + ry * tSize) - scrollY + windowPos.y
                local pmin = imgui.ImVec2(sx0, sy0)
                local pmax = imgui.ImVec2(sx0 + tSize, sy0 + tSize)
                if rx >= M and rx < M + 12 and ry >= M and ry < M + 12 then
                    local c = rx - M
                    local r = ry - M
                    local u0 = (c * baseSize[0]) / atlas_w
                    local v0 = (r * baseSize[0]) / atlas_h
                    local u1 = ((c + 1) * baseSize[0]) / atlas_w
                    local v1 = ((r + 1) * baseSize[0]) / atlas_h
                    drawList:AddImage(
                        texture,
                        pmin, pmax,
                        imgui.ImVec2(u0, v0),
                        imgui.ImVec2(u1, v1)
                    )
                else
                    drawList:AddImage(
                        texture,
                        pmin, pmax,
                        imgui.ImVec2(fastmapOceanOffsets.x, fastmapOceanOffsets.y),
                        imgui.ImVec2(fastmapOceanOffsets.z, fastmapOceanOffsets.w)
                    )
                end
            end
        end
    end
end

-- scratch color reused across every zone every frame (was a fresh table
-- per zone per frame - with a full pool that's up to 1024 allocations)
local gzScratchColor = {r = 0, g = 0, b = 0, a = 0.6}

local function fastmapGangzones(drawList, scrollX, scrollY, windowPos, name)
    local mapData = customMapData[name]
    local gangZoneData = capture().refreshGangZonePool()
    if gangZoneData then
        local currentTime = os.clock()
        local flashFactor = (math.sin(currentTime * math.pi * 2) + 1) / 2

        for i = 0, 1023 do
            if gangZoneData.iIsListed[i] ~= 0 and gangZoneData.pGangzone[i] ~= nil then
                local pos = gangZoneData.pGangzone[i].fPosition
                local mainColor = colors.convertColor(gangZoneData.pGangzone[i].dwColor, true, true)
                local altColor = colors.convertColor(gangZoneData.pGangzone[i].dwAltColor or gangZoneData.pGangzone[i].dwColor, true, true)

                local currentColor = gzScratchColor
                currentColor.r = mainColor.r + (altColor.r - mainColor.r) * flashFactor
                currentColor.g = mainColor.g + (altColor.g - mainColor.g) * flashFactor
                currentColor.b = mainColor.b + (altColor.b - mainColor.b) * flashFactor
                currentColor.a = mainColor.a or 0.6
            
                local minX, maxX = math.min(pos[0], pos[2]), math.max(pos[0], pos[2])
                local minY, maxY = math.min(pos[1], pos[3]), math.max(pos[1], pos[3])
                if currentMapRotationEnabled then
                    local x1, y1 = convertGameCoordsToImGuiMapCoords(minX, minY, nil, nil, mapData.zoom[0])
                    local x2, y2 = convertGameCoordsToImGuiMapCoords(maxX, minY, nil, nil, mapData.zoom[0])
                    local x3, y3 = convertGameCoordsToImGuiMapCoords(maxX, maxY, nil, nil, mapData.zoom[0])
                    local x4, y4 = convertGameCoordsToImGuiMapCoords(minX, maxY, nil, nil, mapData.zoom[0])

                    local p1 = imgui.ImVec2(x1 - scrollX + windowPos.x, y1 - scrollY + windowPos.y)
                    local p2 = imgui.ImVec2(x2 - scrollX + windowPos.x, y2 - scrollY + windowPos.y)
                    local p3 = imgui.ImVec2(x3 - scrollX + windowPos.x, y3 - scrollY + windowPos.y)
                    local p4 = imgui.ImVec2(x4 - scrollX + windowPos.x, y4 - scrollY + windowPos.y)

                    local col = imgui.GetColorU32Vec4(imgui.ImVec4(
                        currentColor.b,
                        currentColor.g,
                        currentColor.r,
                        currentColor.a
                    ))
                    drawList:AddTriangleFilled(p1, p2, p3, col)
                    drawList:AddTriangleFilled(p1, p3, p4, col)
                else
                    local x1, y1 = convertGameCoordsToImGuiMapCoords(minX, minY, nil, nil, mapData.zoom[0])
                    local x2, y2 = convertGameCoordsToImGuiMapCoords(maxX, maxY, nil, nil, mapData.zoom[0])

                    local screenX1 = x1 - scrollX + windowPos.x
                    local screenY1 = y1 - scrollY + windowPos.y
                    local screenX2 = x2 - scrollX + windowPos.x
                    local screenY2 = y2 - scrollY + windowPos.y

                    drawList:AddRectFilled(
                        imgui.ImVec2(screenX1, screenY1),
                        imgui.ImVec2(screenX2, screenY2),
                        imgui.GetColorU32Vec4(imgui.ImVec4(
                            currentColor.b,
                            currentColor.g,
                            currentColor.r,
                            currentColor.a
                        ))
                    )
                end
            end
        end
    end
end

-- GTA SA radar-blip flag bytes (tRadarTrace.m_Flags1 / m_Flags2). Byte 1 holds
-- single-bit flags plus a 2-bit coord-appearance field; byte 2 packs three
-- fields (display / type / appearance).
local RADAR_FLAGS1 = {
    BRIGHT = 0x01, TRACKING = 0x02, SHORT_RANGE = 0x04, FRIENDLY = 0x08,
    BLIP_REMAIN = 0x10, BLIP_FADE = 0x20, COORD_APPEARANCE_MASK = 0xC0
}
local RADAR_FLAGS2 = {
    DISPLAY_MASK = 0x03, TYPE_MASK = 0x3C, TYPE_SHIFT = 2,
    APPEARANCE_MASK = 0xC0, APPEARANCE_SHIFT = 6
}
local RADAR_FLAG1_BITS = {"BRIGHT", "TRACKING", "SHORT_RANGE", "FRIENDLY", "BLIP_REMAIN", "BLIP_FADE"}

-- CRadar::MAX_RADAR_TRACES. ms_RadarTrace is exactly 175 entries of 0x28 bytes:
-- 0xBA86F0 + 175*0x28 == 0xBAA248, which is where vec2DRadarOrigin starts.
local MAX_RADAR_TRACES = 175

-- Decode a radar blip's two flag bytes - pass icon.m_Flags1, icon.m_Flags2.
-- Returns: list of set byte-1 flags, the 2-bit coord-appearance, and byte-2's
-- display / type / appearance. Single bits are tested with band (a byte can have
-- several set at once); the packed fields are masked then shifted down. Uses the
-- PASSED bytes, not a global - the caller supplies the current icon's flags.
local function calculateRadarFlags(flags1, flags2)
    local flagsSet = {}
    for _, flagName in ipairs(RADAR_FLAG1_BITS) do
        if bit.band(flags1, RADAR_FLAGS1[flagName]) ~= 0 then
            flagsSet[#flagsSet + 1] = flagName
        end
    end
    local coordAppearance = bit.rshift(bit.band(flags1, RADAR_FLAGS1.COORD_APPEARANCE_MASK), 6)

    local display    = bit.band(flags2, RADAR_FLAGS2.DISPLAY_MASK)
    local blipType   = bit.rshift(bit.band(flags2, RADAR_FLAGS2.TYPE_MASK), RADAR_FLAGS2.TYPE_SHIFT)
    local appearance = bit.rshift(bit.band(flags2, RADAR_FLAGS2.APPEARANCE_MASK), RADAR_FLAGS2.APPEARANCE_SHIFT)

    return flagsSet, coordAppearance, display, blipType, appearance
end

-- eBlipDisplay. CRadar::DrawCoordBlip bails unless the flag is BLIPONLY or
-- BOTH - MARKERONLY means "world marker, no radar blip", so those must not be
-- drawn on the map even though they are live, tracking blips.
local BLIP_DISPLAY_MARKERONLY, BLIP_DISPLAY_BLIPONLY, BLIP_DISPLAY_BOTH = 1, 2, 3
local function blipShowsOnRadar(display)
    return display == BLIP_DISPLAY_BLIPONLY or display == BLIP_DISPLAY_BOTH
end

-- CHudColours::m_aColours, read live rather than hardcoded so anything that
-- repaints the HUD table is picked up. 15 CRGBA entries; indices are eHudColours.
local hudColours = ffi.cast("CRGBA*", 0xBAB22C)
local HUD_RED, HUD_GREEN, HUD_LIGHT_BLUE, HUD_LIGHT_GRAY = 0, 1, 3, 4
local HUD_GOLD, HUD_DARK_GRAY, HUD_DARK_RED             = 6, 8, 9
local HUD_DARK_GREEN, HUD_CREAM, HUD_BLUE               = 10, 11, 13

local function hudRGBA(index)
    local c = hudColours[index]
    return { r = c.r, g = c.g, b = c.b, a = c.a }
end

-- Port of CRadar::GetRadarTraceColour. eBlipColour is an enum only for 0..8;
-- the original's `default:` returns the field verbatim, so any higher value is
-- a literal 0xRRGGBBAA that a script (or SA-MP, for player markers) wrote in.
local function getRadarTraceColour(colour, bright, friendly)
    if colour == 0 or colour == 5 then                      -- RED / REDCOPY
        return hudRGBA(bright and HUD_RED or HUD_DARK_RED)
    elseif colour == 1 then                                 -- GREEN
        return hudRGBA(bright and HUD_GREEN or HUD_DARK_GREEN)
    elseif colour == 2 or colour == 6 then                  -- BLUE / BLUECOPY
        return hudRGBA(bright and HUD_LIGHT_BLUE or HUD_BLUE)
    elseif colour == 3 then                                 -- WHITE
        return hudRGBA(bright and HUD_LIGHT_GRAY or HUD_DARK_GRAY)
    elseif colour == 4 then                                 -- YELLOW
        return hudRGBA(bright and HUD_CREAM or HUD_GOLD)
    elseif colour == 7 then                                 -- THREAT
        return hudRGBA(friendly and HUD_BLUE or HUD_RED)
    elseif colour == 8 then                                 -- DESTINATION
        return hudRGBA(HUD_CREAM)
    end
    -- Literals are packed ABGR (0xAABBGGRR), NOT the RGBA that gta-reversed's
    -- CRGBA(uint32) ctor assumes. That ctor pairs with CRGBA::ToInt, which the
    -- game uses for its own colours -- but SA-MP writes these values, and it
    -- uses the byte order you get from reinterpreting {r,g,b,a} on a
    -- little-endian machine (the same layout as CRGBA::ToIntABGR, the one
    -- marked "[For ImGui]"). Observed: a red checkpoint stores 0x000003ED,
    -- which is only red read this way -> (0xED, 0x03, 0x00) with alpha 0.
    return {
        r = bit.band(colour, 0xFF),
        g = bit.band(bit.rshift(colour,  8), 0xFF),
        b = bit.band(bit.rshift(colour, 16), 0xFF),
        a = bit.band(bit.rshift(colour, 24), 0xFF),
    }
end

-- Port of tRadarTrace::GetStaticColour. Appearance overrides the colour field
-- outright for THREAT/UNK; only FRIEND consults m_nColour. Note the original
-- hardcodes friendly=false here, so BLIP_COLOUR_THREAT resolves to red on this
-- path regardless of the trace's own m_bFriendly bit - kept as-is deliberately.
local function getTraceStaticColour(icon, appearance)
    if appearance == 1 then     -- BLIP_FLAG_THREAT
        return hudRGBA(HUD_BLUE)
    elseif appearance == 2 then -- BLIP_FLAG_UNK
        return hudRGBA(HUD_RED)
    end
    local bright = bit.band(icon.m_Flags1, RADAR_FLAGS1.BRIGHT) ~= 0
    local c = getRadarTraceColour(icon.m_nColour, bright, false)

    -- The colour's own alpha only counts when BLIP_FADE is set: DrawCoordBlip
    -- passes `m_bBlipFade ? color.a : CalculateBlipAlpha(realDist)`, so with the
    -- flag clear the game throws the alpha away and fades by distance instead.
    -- That matters here because SA-MP ships these with alpha 0 -- honouring it
    -- would draw a fully transparent square. Distance fade is meaningless on a
    -- zoomed-out map, so substitute opaque.
    if bit.band(icon.m_Flags1, RADAR_FLAGS1.BLIP_FADE) == 0 then
        c.a = 255
    end
    return c
end

-- Forward-declared: fastmapIcons (below) calls renderCheckpoint for sprite-0
-- (destination) blips, but renderCheckpoint is defined further down. Declaring
-- it here makes that call resolve to THIS upvalue - a bare `local` at the
-- definition would create a fresh shadow and leave this reference a nil global,
-- and the nil-call unwinds past EndChild/PopClipRect/PopStyleVar in renderMap
-- and corrupts the whole map layout (blank map, icons stuck in the corner).
local renderCheckpoint

-- CRadar::SetCoordBlip hardcodes m_nBlipSize = 1 and only ChangeBlipScale ever
-- moves it, so every blip the *game* creates is size 1. SA-MP's player markers
-- come through the same array at size 2 (off-stream, BLIP_COORD with no entity)
-- and size 3 (streamed, BLIP_CHAR). Size is what separates a real checkpoint
-- from a player - colour can't, because SA-MP writes non-colour values there.
local GAME_BLIP_SIZE = 1

-- Tells an SA-MP player marker apart from a real coord blip. Size alone cannot
-- do it: CRadar::SetCoordBlip hardcodes size 1, so size 1 rules a trace IN as a
-- game blip, but SA-MP uses several sizes and a checkpoint has been seen at
-- size 3 -- so size can never rule one OUT. The deciding test is m_nColour:
-- SA-MP stores the player id there (verified against sampGetPlayerIdByCharHandle),
-- so a value resolving to a *connected* player is a marker, while anything else
-- is a packed colour. The checkpoint that exposed this held 1005, past
-- MAX_PLAYERS, and used to be misfiled as a player -- which then rendered white,
-- because safeGetPlayerColor falls back to white for an id it cannot resolve.
local function traceIsPlayerMarker(icon)
    return icon.m_nBlipSize ~= GAME_BLIP_SIZE and isValidPlayerId(icon.m_nColour)
end

-- eRadarSprite ids with a rule of their own. The full enum runs 0..64; only
-- these need naming here.
local RADAR_SPRITE_NONE     = 0
local RADAR_SPRITE_MAP_HERE = 3
local RADAR_SPRITE_WAYPOINT = 41
local RADAR_SPRITE_SPRAY    = 63

-- eBlipType, the field m_Flags2 packs at bits 2..5.
local BLIP_CAR, BLIP_CHAR, BLIP_OBJECT = 1, 2, 3
local BLIP_COORD, BLIP_CONTACT_POINT   = 4, 5
local BLIP_PICKUP                      = 7

-- The short-range test needs the radar's world centre and its world radius,
-- which the game keeps in CRadar::vec2DRadarOrigin (0xBAA248) and
-- CRadar::m_radarRange (0xBA8314).
--
-- DO NOT READ THOSE. Both are written in exactly one place - CRadar::DrawMap -
-- and DrawMap is reached only from CHud::DrawRadar, which returns early while
-- the radar is switched off. The entry calls displayRadar(not FastMap.Enable[0])
-- every tick, so the moment FastMap is on the game radar stops drawing, DrawMap
-- never runs, and both statics stay frozen at whatever they held at login.
--
-- The symptom is specific enough to be worth recording: MiniMap icons freeze at
-- the set that was in range when you connected, a new area shows none of its
-- icons, and toggling FastMap off and on appears to "fix" it - because that
-- lets the real radar draw again and refresh the statics, for one position. The
-- FastMap window looks fine throughout, since it stands in for the pause map
-- and skips the short-range test entirely.
--
-- So both are recomputed from live state below, the same way DrawMap does it.
local RADAR_MIN_RANGE, RADAR_MAX_RANGE = 180.0, 350.0
local RADAR_MIN_SPEED, RADAR_MAX_SPEED = 0.3, 0.9

local MODEL_VORTEX = 539

local function getPlayerVehicle()
    if MOONDEV or not doesCharExist(PLAYER_PED) or not isCharInAnyCar(PLAYER_PED) then
        return nil
    end
    local car = storeCarCharIsInNoSave(PLAYER_PED)
    if not doesVehicleExist(car) then
        return nil
    end
    return car
end

-- FindPlayerSpeed reads CPhysical::m_vecMoveSpeed - of the player's vehicle
-- while driving, which is the only case that reaches here, since DrawMap
-- answers RADAR_MIN_RANGE for a player on foot before it ever looks at speed.
-- CEntity is 0x38 and CPhysical prepends m_nLastCollisionTime (0x38) plus its
-- flags word (0x3C), so the vector starts at 0x40. Per-frame velocity, which is
-- the unit RADAR_MIN_SPEED and RADAR_MAX_SPEED are in.
local function getVehicleMoveSpeed(car)
    local ptr = getCarPointer(car)
    if ptr == nil or ptr == 0 then
        return 0
    end
    local v = ffi.cast("float*", ptr + 0x40)
    return math.sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2])
end

-- Port of the m_radarRange half of CRadar::DrawMap. Not ported: the
-- CTheScripts::RadarZoomValue subtraction (SA-MP leaves it at 0) and the
-- remote-controlled-player branch.
local function currentRadarRange()
    local car = getPlayerVehicle()
    if car == nil then
        return RADAR_MIN_RANGE
    end

    local model = getCarModel(car)
    if isThisModelAPlane(model) and model ~= MODEL_VORTEX then
        -- Yes, altitude, not speed - the original names it speedZ and divides
        -- the plane's z by 200, so the radar zooms out as you climb.
        local _, _, z = getCarCoordinates(car)
        local speedZ = z / 200.0
        if speedZ < RADAR_MIN_SPEED then
            return RADAR_MAX_RANGE - 10.0
        elseif speedZ < RADAR_MAX_SPEED then
            return (speedZ - RADAR_MIN_SPEED) * (1.0 / 60.0) + (RADAR_MAX_RANGE - 10.0)
        end
        return RADAR_MAX_RANGE
    end

    local speed = getVehicleMoveSpeed(car)
    if speed < RADAR_MIN_SPEED then
        return RADAR_MIN_RANGE
    elseif speed >= RADAR_MAX_SPEED then
        return RADAR_MAX_RANGE
    end
    return (speed - RADAR_MIN_SPEED) * (850.0 / (RADAR_MIN_SPEED * 10.0)) + RADAR_MIN_RANGE
end

-- CRadar::DisplayThisBlip's sprite classification, flattened to a lookup.
-- DrawBlips walks the whole trace array once per priority - 1, then 2, then 3 -
-- so the priority is also the stacking order: location icons at the bottom,
-- "other" over them, contact/mission icons on top. Anything unlisted is
-- priority 2, the switch's `default:`.
local BLIP_PRIORITY_LOCATIONS, BLIP_PRIORITY_OTHER, BLIP_PRIORITY_CONTACTS = 1, 2, 3
local blipSpritePriority = {}
for _, id in ipairs({ 5, 6, 7, 9, 10, 11, 14, 17, 22, 27, 29, 30, 33, 35, 36, 39, 45, 48, 49, 50, 51, 52, 53, 54, 55, 63 }) do
    blipSpritePriority[id] = BLIP_PRIORITY_LOCATIONS
end
for _, id in ipairs({ 8, 12, 13, 15, 16, 18, 21, 23, 24, 25, 26, 28, 34, 37, 38, 40, 42, 43, 44, 46, 47, 58, 59, 60, 61, 62 }) do
    blipSpritePriority[id] = BLIP_PRIORITY_CONTACTS
end
-- NONE/WHITE/CENTRE/MAP_HERE/NORTH are the switch's always-true group: the
-- original answers true for EVERY priority, so DrawBlips draws them once per
-- pass. Folded into the first pass instead of drawing them three times over.
for id = 0, 4 do
    blipSpritePriority[id] = BLIP_PRIORITY_LOCATIONS
end

-- The other half of DisplayThisBlip. With the player inside an interior
-- (CGame::CanSeeOutSideFromCurrArea() is `currArea == 0`, which is what
-- getActiveInterior reports) the switch collapses to this whitelist and every
-- other sprite is hidden outright.
local INTERIOR_BLIP_SPRITES = {
    [0] = true, [1] = true, [2] = true, [3] = true, [4] = true,
    [25] = true, -- MAFIACASINO
    [36] = true, -- SCHOOL
    [41] = true, -- WAYPOINT
    [44] = true, -- TRIADSCASINO
    [52] = true, -- CASH
}

-- The pass a sprite draws in, or nil when it must not draw at all.
--
-- Not ported: the three FrontEndMenuManager blip-category toggles the original
-- ANDs in on its priority < 0 path. They are the pause-menu map-legend
-- checkboxes, they initialise to true (CMenuManager::LoadSettings), and their
-- offsets are not validated anywhere in gta-reversed - reading the wrong byte
-- would silently blank every icon on the map, so they are held at their
-- default of "on".
local function displayThisBlipPriority(sprite, outside)
    if not outside and not INTERIOR_BLIP_SPRITES[sprite] then
        return nil
    end
    return blipSpritePriority[sprite] or BLIP_PRIORITY_OTHER
end

-- tRadarTrace::GetWorldPos plus the entity resolution DrawEntityBlip does.
-- SetEntityBlip never writes m_vPosition - SetCoordBlip is its only writer in
-- all of Radar.cpp - so a BLIP_CAR/CHAR/OBJECT row carries whatever the slot
-- held last, observed as 0,0,0. Its live position has to come from
-- m_nEntityHandle, which is a CPools ref ((poolIndex << 8) | ref), the same
-- format MoonLoader's script handles use, so it goes straight into the
-- does*Exist / get*Coordinates pair.
--
-- Not ported: GetWorldPos also asks m_pEntryExit for a position relative to
-- the outside world when the blip belongs to an interior door. SA-MP never
-- creates those and CEntryExit is not mapped here.
local function traceWorldPos(icon, blipType)
    if blipType == BLIP_COORD or blipType == BLIP_CONTACT_POINT then
        return icon.m_vPosition.x, icon.m_vPosition.y
    end

    -- tonumber for the same reason the sprite id gets it: the field is uint32
    -- cdata, and these go straight into MoonLoader's opcode wrappers.
    local handle = tonumber(icon.m_nEntityHandle)
    if blipType == BLIP_CAR then
        if doesVehicleExist(handle) then
            return getCarCoordinates(handle)
        end
    elseif blipType == BLIP_CHAR then
        if doesCharExist(handle) then
            return getCharCoordinates(handle)
        end
    elseif blipType == BLIP_OBJECT then
        if doesObjectExist(handle) then
            -- moonloader_reference.lua documents 01BB as returning a leading
            -- result boolean that 00A0/00AA do not, and it lists the same
            -- boolean for opcodes that certainly have no return value - so the
            -- signature is read off the call rather than trusted.
            local a, b, c, d = getObjectCoordinates(handle)
            if d ~= nil then
                return b, c
            end
            return a, b
        end
    end
    -- BLIP_PICKUP's handle indexes CPickups::aPickUps, not a CPools ref, so it
    -- cannot be resolved this way. BLIP_SPOTLIGHT / BLIP_AIRSTRIP are drawn by
    -- DrawEntityBlip from state we do not read either. None are sprite-bearing
    -- on a SA-MP server.
    return nil
end

-- Port of CRadar::DrawRadarSprite. Two things there are load-bearing: the
-- sprite is CENTRED on the blip position (`x - w, y - h, x + w, y + h`, not
-- anchored at a corner), and it is always drawn opaque and untinted - a blip
-- sprite never takes the trace's colour, unlike the square height markers.
-- The atlas cell stands in for the game's per-sprite CSprite2d.
local function renderSpriteBlip(drawList, scrollX, scrollY, windowPos, name, sprite, worldX, worldY)
    if imguiTextures.mapIcons == nil then
        return
    end

    local u0, v0, u1, v1 = getTextureRect(ICONS_ATLAS, sprite)
    if not u0 then
        return
    end

    local mapData = customMapData[name]
    local size = mapData.sizes.Icon[0]
    -- Per-icon padding, NOT the window frame. This used to read
    -- menu[name].borderSize - the thickness of the map window's border - which
    -- meant the frame and the map icons were the same number: thickening the
    -- border silently grew every icon by the same amount. Invisible while that
    -- value was hardcoded at 12/6; a visible bug the moment it became a slider.
    local borderSize = mapData.borderSizes.Icon[0]
    local half = size / 2

    local iconX, iconY = convertGameCoordsToImGuiMapCoords(worldX, worldY, nil, nil, mapData.zoom[0])
    local screenX = iconX - scrollX + windowPos.x - half
    local screenY = iconY - scrollY + windowPos.y - half
    if mapData.displayIconsOnEdge[0] then
        screenX, screenY = calculateEdgeOfScreen(windowPos, half, screenX, screenY)
    end

    drawList:AddImage(
        imguiTextures.mapIcons,
        imgui.ImVec2(screenX - (borderSize / 2), screenY - (borderSize / 2)),
        imgui.ImVec2(screenX + size + (borderSize / 2), screenY + size + (borderSize / 2)),
        imgui.ImVec2(u0, v0),
        imgui.ImVec2(u1, v1)
    )
end

-- Sprite blips sorted into their DisplayThisBlip priority pass, as flat
-- {sprite, x, y} triples. DrawBlips rescans all 175 traces once per priority;
-- one pass that buckets them costs the same as the old single pass and saves
-- the other two. Preallocated and refilled in place - counts are the live
-- lengths - so a frame that draws 50 icons across two map windows allocates
-- nothing.
local iconBuckets = { {}, {}, {} }
local iconBucketCounts = { 0, 0, 0 }

local function fastmapIcons(drawList, scrollX, scrollY, windowPos, name)
    if radarTrace == nil then
        return
    end

    -- FastMap stands in for FrontEndMenuManager.m_bDrawingMap (the pause map)
    -- and MiniMap for the radar. That distinction is the game's own and it is
    -- what decides whether a SHORT_RANGE blip - SA-MP's MAPICON_LOCAL - may
    -- draw from anywhere or only from inside radar range.
    local drawingMap = name ~= "MiniMap"
    local outside = getActiveInterior() == 0

    -- Once per frame, not once per trace: the origin is the player and the
    -- range depends only on what they are driving and how fast.
    local originX, originY, radarRange
    if not drawingMap then
        originX, originY = getCharCoordinates(PLAYER_PED)
        radarRange = currentRadarRange()
    end

    iconBucketCounts[1], iconBucketCounts[2], iconBucketCounts[3] = 0, 0, 0

    local waypointFound = false
    local waypointX, waypointY

    for i = 0, MAX_RADAR_TRACES - 1 do
        local icon = radarTrace[i]

        -- TRACKING is the game's own "this slot is live" bit (CRadar::DrawBlips
        -- skips every trace without it, and ClearActualBlip clears it). Slots
        -- that fail it still hold stale position/colour data from whatever blip
        -- used them last, so gate on it before reading anything else.
        if bit.band(icon.m_Flags1, RADAR_FLAGS1.TRACKING) == 0 then
            goto continue
        end

        do
            -- tonumber, not the raw field: m_nBlipSprite is an int8_t cdata,
            -- and a cdata used as a table key is the cdata OBJECT - it never
            -- matches an integer key, so blipSpritePriority and
            -- INTERIOR_BLIP_SPRITES would both miss on every sprite and every
            -- icon would vanish the moment the player stepped into an interior.
            local sprite = tonumber(icon.m_nBlipSprite)
            -- Sprites 2..63 excluding MAP_HERE: computeAtlasRect on the
            -- 4096x128 / 64px / pad-2 atlas yields exactly those cells, and
            -- RADAR_SPRITE_TORENO (64) has none. A trace with no sprite is a
            -- height marker and belongs to fastmapCoordBlips.
            if sprite < ICONS_ATLAS.first_id or sprite > RADAR_SPRITE_SPRAY or sprite == RADAR_SPRITE_MAP_HERE then
                goto continue
            end

            local _, _, display, blipType = calculateRadarFlags(icon.m_Flags1, icon.m_Flags2)

            -- DrawCoordBlip bails on anything but BLIPONLY/BOTH for sprites
            -- too, not just for the squares. MARKERONLY means "world marker,
            -- no radar blip" - a server that sets it does not want the icon on
            -- the map, which is the whole point of the flag.
            if not blipShowsOnRadar(display) then
                goto continue
            end

            local worldX, worldY = traceWorldPos(icon, blipType)
            if worldX == nil then
                goto continue
            end

            for _, ignoreIcon in ipairs(ignoreMapIcons) do
                if math.abs(worldX - ignoreIcon.x) < 1 and math.abs(worldY - ignoreIcon.y) < 1 then
                    goto continue
                end
            end

            -- The waypoint is deferred: DrawBlips runs a second loop after the
            -- priority passes for RADAR_SPRITE_WAYPOINT alone, so it lands on
            -- top of every other sprite no matter what it overlaps.
            if sprite == RADAR_SPRITE_WAYPOINT then
                waypointFound = true
                waypointX, waypointY = worldX, worldY
                goto continue
            end

            -- `!m_bShortRange || zoomedDist <= 1.0 || m_bDrawingMap`, where
            -- zoomedDist is |world - origin| / range - so the normalised
            -- comparison against 1.0 is just distance against range. Not
            -- ported: the original substitutes 255.0 for the distance while
            -- CTheScripts::RadarZoomValue is non-zero, which hides every
            -- short-range blip during a scripted zoom. SA-MP leaves that at 0.
            if bit.band(icon.m_Flags1, RADAR_FLAGS1.SHORT_RANGE) ~= 0 and not drawingMap then
                local dx, dy = worldX - originX, worldY - originY
                if math.sqrt(dx * dx + dy * dy) > radarRange then
                    goto continue
                end
            end

            local priority = displayThisBlipPriority(sprite, outside)
            if priority == nil then
                goto continue
            end

            local bucket = iconBuckets[priority]
            local n = iconBucketCounts[priority] * 3
            bucket[n + 1], bucket[n + 2], bucket[n + 3] = sprite, worldX, worldY
            iconBucketCounts[priority] = iconBucketCounts[priority] + 1
        end

        ::continue::
    end

    for priority = 1, 3 do
        local bucket = iconBuckets[priority]
        for n = 0, iconBucketCounts[priority] - 1 do
            renderSpriteBlip(drawList, scrollX, scrollY, windowPos, name,
                bucket[n * 3 + 1], bucket[n * 3 + 2], bucket[n * 3 + 3])
        end
    end

    if waypointFound then
        renderSpriteBlip(drawList, scrollX, scrollY, windowPos, name, RADAR_SPRITE_WAYPOINT, waypointX, waypointY)
    end

    if waypointFound ~= wasWaypointPlaced[0] then
        wasWaypointPlaced[0] = waypointFound
        FastMap.Waypoint[0] = waypointFound
    end
end

-- The non-sprite half of CRadar::DrawCoordBlip: a BLIP_COORD trace with no
-- sprite is a square/triangle height marker, which on a SA-MP server is a
-- server-placed checkpoint. Split out of fastmapIcons so the two can be
-- ordered independently - the game draws all the squares before any sprite
-- (DrawBlips does isSprite = false first), but on a map you actually navigate
-- by, the destination marker is the one thing that must never end up under a
-- shop icon, so it is drawn with the checkpoints at the top of the stack.
--
-- BLIP_CHAR/BLIP_CAR traces are covered by fastmapPlayers and fastmapVehicles
-- (via the SA-MP APIs, which also give us ids and names), so only BLIP_COORD
-- is claimed here. Size ~= 1 with a colour that resolves to a connected player
-- means SA-MP put it there: an off-stream player marker, which fastmapPlayers
-- claims and resolves m_nColour as the player id. Drawing it here as well
-- would stack a checkpoint square on top of every distant player.
local function fastmapCoordBlips(drawList, scrollX, scrollY, windowPos, name)
    if radarTrace == nil then
        return
    end

    for i = 0, MAX_RADAR_TRACES - 1 do
        local icon = radarTrace[i]
        if bit.band(icon.m_Flags1, RADAR_FLAGS1.TRACKING) ~= 0 and icon.m_nBlipSprite == RADAR_SPRITE_NONE then
            local _, _, display, blipType, appearance = calculateRadarFlags(icon.m_Flags1, icon.m_Flags2)
            if blipShowsOnRadar(display) and blipType == BLIP_COORD and not traceIsPlayerMarker(icon) then
                renderCheckpoint(drawList, scrollX, scrollY, windowPos, name,
                    icon.m_vPosition.x, icon.m_vPosition.y, icon.m_vPosition.z,
                    0, getTraceStaticColour(icon, appearance))
            end
        end
    end
end

--[[
    Height-marker geometry: why a box is not drawn at `size`.

    Every height marker on this map - checkpoint, vehicle, player - is a filled
    box while the target is at your level, and a triangle when it is above or
    below. The triangle is deliberately drawn OUTSIDE the box, padded by
    HEIGHT_TRI_PAD on each side and again at its point, so it spans
    (size + 2*pad) wide by (size + pad) tall.

    Despite the bigger bounding box the triangle carries HALF the ink, because
    that is what a triangle is. At the full map's defaults (size 12.8) the box
    covers 164 px2 against the arrow's 113 - about 45% more - and that is what
    reads as "the squares are bigger than the arrows" even though both come from
    the same icon setting.

    So the box is matched to the arrow on AREA rather than on side length:

        side = sqrt(triangle area) = sqrt(0.5 * (size + 2*pad) * (size + pad))

    CLAMPED TO SHRINK ONLY. The padding is a fixed pixel amount, so it dominates
    at small sizes: on the mini map (size 3.84) the same formula wants a LARGER
    box, because down there the arrow really is the bigger shape. Growing the
    marker is not what anyone means by "make them match", so the clamp keeps
    this a correction where the box is too heavy and a no-op everywhere else.

    Defined ABOVE the three renderers on purpose. They are closures, so a local
    declared after them would not be in scope and would resolve as a nil global
    at call time - a crash in a render path, found the only way that is cheap:
    before shipping it.
]]
local HEIGHT_TRI_PAD = 1.5

local function heightBoxSide(size)
    local matched = math.sqrt(0.5 * (size + HEIGHT_TRI_PAD * 2) * (size + HEIGHT_TRI_PAD))
    return matched < size and matched or size
end

renderCheckpoint = function(drawList, scrollX, scrollY, windowPos, name, cpX, cpY, cpZ, cpType, cpColor)
    local mapData = customMapData[name]
    local size = mapData.sizes.Checkpoint[0]
    local borderSize = mapData.borderSizes.Checkpoint[0]

    local checkpointX, checkpointY = convertGameCoordsToImGuiMapCoords(cpX, cpY, nil, nil, mapData.zoom[0])
    -- Every shape CRadar draws is CENTRED on the blip position: ShowRadarTrace
    -- and ShowRadarTraceWithHeight both span `pos - size` to `pos + size`, and
    -- DrawRadarSprite does the same. Subtracting half here keeps the rest of
    -- the function working in the top-left coordinates it already uses (which
    -- is also what calculateEdgeOfScreen expects) while putting the shape where
    -- the game puts it - previously each blip sat half its own size down and to
    -- the right of its position, so a checkpoint and its icon never lined up.
    local half = size / 2
    local checkpointScreenX = checkpointX - scrollX + windowPos.x - half
    local checkpointScreenY = checkpointY - scrollY + windowPos.y - half
    checkpointScreenX, checkpointScreenY = calculateEdgeOfScreen(windowPos, half, checkpointScreenX, checkpointScreenY)
    local _, _, playerZ = getCharCoordinates(PLAYER_PED)
    local dz = cpZ - playerZ
    -- CRadar::DrawCoordBlip's GetHeight: above the player by more than 2m is an
    -- up-pointing triangle (RADAR_TRACE_LOW), below by more than 4m is a
    -- down-pointing one (RADAR_TRACE_HIGH), anything between is a box. The
    -- window is deliberately lopsided in the original. Applied to markers and
    -- checkpoints too so every shape on the map reads the same way.
    local ABOVE_THRESHOLD, BELOW_THRESHOLD = 2.0, -4.0
    local cx, cy = checkpointScreenX + half, checkpointScreenY + half
    local fillCol = imgui.GetColorU32Vec4(imgui.ImVec4(cpColor.r / 255, cpColor.g / 255, cpColor.b / 255, cpColor.a / 255))
    if dz <= ABOVE_THRESHOLD and dz >= BELOW_THRESHOLD then --middle
        -- Matched to the arrow's ink rather than drawn at `size` (heightBoxSide),
        -- and centred on (cx, cy) - the same point the arrow branches use - so
        -- the marker does not shift as the target crosses a level.
        local box = heightBoxSide(size)
        local bx, by = cx - box / 2, cy - box / 2
        drawList:AddRectFilled(
            imgui.ImVec2(bx, by),
            imgui.ImVec2(bx + box, by + box),
            fillCol
        )
        drawList:AddRect(
            imgui.ImVec2(bx - (borderSize / 2), by - (borderSize / 2)),
            imgui.ImVec2(bx + box + (borderSize / 2), by + box + (borderSize / 2)),
            imgui.GetColorU32Vec4(imgui.ImVec4(0, 0, 0, cpColor.a / 255)),
            0.0,
            0,
            borderSize
        )
    elseif dz < BELOW_THRESHOLD then -- below the player: down-pointing (RADAR_TRACE_HIGH)
        local p1 = imgui.ImVec2(cx, cy + half + HEIGHT_TRI_PAD)
        local p2 = imgui.ImVec2(cx - half - HEIGHT_TRI_PAD, cy - half)
        local p3 = imgui.ImVec2(cx + half + HEIGHT_TRI_PAD, cy - half)
        drawList:AddTriangleFilled(p1, p2, p3, fillCol)
        drawList:AddTriangle(p1, p2, p3, imgui.GetColorU32Vec4(imgui.ImVec4(0, 0, 0, cpColor.a / 255)), borderSize * 2)
    else -- above the player: up-pointing (RADAR_TRACE_LOW)
        local p1 = imgui.ImVec2(cx, cy - half - HEIGHT_TRI_PAD)
        local p2 = imgui.ImVec2(cx - half - HEIGHT_TRI_PAD, cy + half)
        local p3 = imgui.ImVec2(cx + half + HEIGHT_TRI_PAD, cy + half)
        drawList:AddTriangleFilled(p1, p2, p3, fillCol)
        drawList:AddTriangle(p1, p2, p3, imgui.GetColorU32Vec4(imgui.ImVec4(0, 0, 0, cpColor.a / 255)), borderSize * 2)
    end
end

local renderVehicle = function(drawList, scrollX, scrollY, windowPos, name, vX, vY, vZ)
    local mapData = customMapData[name]
    local size = mapData.sizes.Vehicle[0]
    local borderSize = mapData.borderSizes.Vehicle[0]
    local vehicleX, vehicleY = convertGameCoordsToImGuiMapCoords(vX, vY, nil, nil, mapData.zoom[0])
    local half = size / 2
    local vehicleScreenX = vehicleX - scrollX + windowPos.x - half
    local vehicleScreenY = vehicleY - scrollY + windowPos.y - half
    vehicleScreenX, vehicleScreenY = calculateEdgeOfScreen(windowPos, half, vehicleScreenX, vehicleScreenY)
    if vehicleScreenX == nil or vehicleScreenY == nil then return end
    local vehicleColor = colors.convertColor(clr_DD, true, false)
    local _, _, playerZ = getCharCoordinates(PLAYER_PED)
    local dz = vZ - playerZ
    local thrDown = 2.0 
    local thrUp = 4.0
    local cx = vehicleScreenX + half
    local cy = vehicleScreenY + half
    if dz >= -thrUp and dz <= thrDown then
        -- Matched to the arrow's ink rather than drawn at `size` (heightBoxSide),
        -- centred on the same point the arrow branches use.
        local box = heightBoxSide(size)
        local bx, by = cx - box / 2, cy - box / 2
        drawList:AddRectFilled(
            imgui.ImVec2(bx, by),
            imgui.ImVec2(bx + box, by + box),
            imgui.GetColorU32Vec4(imgui.ImVec4(vehicleColor.r, vehicleColor.g, vehicleColor.b, 0.5))
        )
        drawList:AddRect(
            imgui.ImVec2(bx - (borderSize / 2), by - (borderSize / 2)),
            imgui.ImVec2(bx + box + (borderSize / 2), by + box + (borderSize / 2)),
            imgui.GetColorU32Vec4(imgui.ImVec4(0, 0, 0, 1.0)),
            0.0,
            0,
            borderSize
        )
    elseif dz < -thrUp then
        local p1 = imgui.ImVec2(cx, cy + half + HEIGHT_TRI_PAD)
        local p2 = imgui.ImVec2(cx - half - HEIGHT_TRI_PAD, cy - half)
        local p3 = imgui.ImVec2(cx + half + HEIGHT_TRI_PAD, cy - half)
        local fillCol = imgui.GetColorU32Vec4(imgui.ImVec4(vehicleColor.r, vehicleColor.g, vehicleColor.b, 0.5))
        drawList:AddTriangleFilled(p1, p2, p3, fillCol)
        drawList:AddTriangle(p1, p2, p3, imgui.GetColorU32Vec4(imgui.ImVec4(0, 0, 0, 1.0)), borderSize * 2)
    elseif dz > thrDown then
        -- was `cy and cx or cx`, a leftover that evaluated to cx either way
        local p1 = imgui.ImVec2(cx, cy - half - HEIGHT_TRI_PAD)
        local p2 = imgui.ImVec2(cx - half - HEIGHT_TRI_PAD, cy + half)
        local p3 = imgui.ImVec2(cx + half + HEIGHT_TRI_PAD, cy + half)
        local fillCol = imgui.GetColorU32Vec4(imgui.ImVec4(vehicleColor.r, vehicleColor.g, vehicleColor.b, 0.5))
        drawList:AddTriangleFilled(p1, p2, p3, fillCol)
        drawList:AddTriangle(p1, p2, p3, imgui.GetColorU32Vec4(imgui.ImVec4(0, 0, 0, 1.0)), borderSize * 2)
    end
end

local showAllPlayers = false -- default: only show players the server wants on the map

local renderPlayer = function(drawList, scrollX, scrollY, windowPos, name, pX, pY, pZ, color)
    local mapData = customMapData[name]
    local size = mapData.sizes.Player[0]
    local borderSize = mapData.borderSizes.Player[0]
    local playerX, playerY = convertGameCoordsToImGuiMapCoords(pX, pY, nil, nil, mapData.zoom[0])
    local half = size / 2
    local playerScreenX = playerX - scrollX + windowPos.x - half
    local playerScreenY = playerY - scrollY + windowPos.y - half
    playerScreenX, playerScreenY = calculateEdgeOfScreen(windowPos, half, playerScreenX, playerScreenY)
    if playerScreenX == nil or playerScreenY == nil then return end
    -- Alpha is the SERVER's visibility control, and it lives in the top byte of
    -- sampGetPlayerColor (0xAARRGGBB). On an RP server it sits at 00 for ordinary
    -- players and is only raised for ones the server wants on the map - most
    -- wanted, hunted, turf participants - so the `a > 0` test below is exactly
    -- what keeps everyone else off it. Never force this opaque: that takes
    -- visibility away from the server and hands it to us.
    local playerColor = colors.convertColor(color, true, true)
    if showAllPlayers then -- only if its true
        playerColor.a = 0.8
    end
    if playerColor.a > 0 then
        local _, _, playerZ = getCharCoordinates(PLAYER_PED)
        local dz = pZ - playerZ
        local thrDown = 2.0
        local thrUp = 4.0
        local cx = playerScreenX + half
        local cy = playerScreenY + half
        if dz >= -thrUp and dz <= thrDown then
            -- Matched to the arrow's ink rather than drawn at `size` - see
            -- heightBoxSide. Centred on (cx, cy), the same point the arrow
            -- branches use, so the marker does not shift as a player moves
            -- between levels.
            local box = heightBoxSide(size)
            local bx, by = cx - box / 2, cy - box / 2
            drawList:AddRectFilled(
                imgui.ImVec2(bx, by),
                imgui.ImVec2(bx + box, by + box),
                imgui.GetColorU32Vec4(imgui.ImVec4(playerColor.r, playerColor.g, playerColor.b, playerColor.a)),
                borderSize
            )
            drawList:AddRect(
                imgui.ImVec2(bx - (borderSize / 2), by - (borderSize / 2)),
                imgui.ImVec2(bx + box + (borderSize / 2), by + box + (borderSize / 2)),
                imgui.GetColorU32Vec4(imgui.ImVec4(0, 0, 0, playerColor.a)),
                0.0,
                0,
                borderSize
            )
        elseif dz > -thrUp then
            local p1 = imgui.ImVec2(cx, cy - half - HEIGHT_TRI_PAD)
            local p2 = imgui.ImVec2(cx - half - HEIGHT_TRI_PAD, cy + half)
            local p3 = imgui.ImVec2(cx + half + HEIGHT_TRI_PAD, cy + half)
            local fillCol = imgui.GetColorU32Vec4(imgui.ImVec4(playerColor.r, playerColor.g, playerColor.b, playerColor.a))
            drawList:AddTriangleFilled(p1, p2, p3, fillCol)
            drawList:AddTriangle(p1, p2, p3, imgui.GetColorU32Vec4(imgui.ImVec4(0, 0, 0, playerColor.a)), borderSize * 2)
        elseif dz < thrDown then
            local p1 = imgui.ImVec2(cx, cy + half + HEIGHT_TRI_PAD)
            local p2 = imgui.ImVec2(cx - half - HEIGHT_TRI_PAD, cy - half)
            local p3 = imgui.ImVec2(cx + half + HEIGHT_TRI_PAD, cy - half)
            local fillCol = imgui.GetColorU32Vec4(imgui.ImVec4(playerColor.r, playerColor.g, playerColor.b, playerColor.a))
            drawList:AddTriangleFilled(p1, p2, p3, fillCol)
            drawList:AddTriangle(p1, p2, p3, imgui.GetColorU32Vec4(imgui.ImVec4(0, 0, 0, playerColor.a)), borderSize * 2)
        end
    end
end

-- CCheckpoints only. C3dMarkers is deliberately NOT drawn here: those entries
-- are the physical cylinders/tubes in the world, not radar content, and the
-- game's radar shows blips and nothing else. Everything that owns a marker also
-- owns a BLIP_COORD trace (SA-MP creates both for one checkpoint, at the same
-- position), so fastmapIcons already puts it on the map -- rendering the marker
-- as well just stacked a second square on top in a slightly different red.
--
-- Consequence to be aware of: a 3d marker placed WITHOUT an accompanying blip
-- will not appear on the map at all. The C3dMarkers plumbing (st3dMarker cdef,
-- the 0xC7DD58 base, CMatrix) has been removed along with it -- note if you ever
-- bring it back that a live marker CANNOT be found via m_IsInUse: that flag is a
-- one-frame token which Render3dMarkers clears before any script gets to run.
-- m_Atomic ~= nil (plus m_Type ~= 257) is the durable test.
local function fastmapCheckpoints(drawList, scrollX, scrollY, windowPos, name)
    for i = 0, 31 do
        local cp = getCheckpoint(i)
        if cp.m_IsUsed then
            local p = cp.m_Pos
            renderCheckpoint(drawList, scrollX, scrollY, windowPos, name, p.x, p.y, p.z, cp.m_Type, cp.m_Colour)
        end
    end
end

local function fastmapVehicles(drawList, scrollX, scrollY, windowPos, name)
    for _, vehicle in ipairs(getAllVehicles()) do
        if getDriverOfCar(vehicle) == -1 and doesVehicleExist(vehicle) then
            local vX, vY, vZ = getCarCoordinates(vehicle)
            renderVehicle(drawList, scrollX, scrollY, windowPos, name, vX, vY, vZ)
        end
    end
end

local function fastmapPlayers(drawList, scrollX, scrollY, windowPos, name)
    local capturedIds = {}
    for _, data in ipairs(getVisiblePlayers(-1, "all")) do
        renderPlayer(drawList, scrollX, scrollY, windowPos, name, data.pos.x, data.pos.y, data.pos.z, data.playerColor)
        capturedIds[data.playerId] = true
    end

    -- Off-stream players, read straight out of CRadar::ms_RadarTrace: SA-MP
    -- parks a BLIP_COORD on every player outside stream range and keeps the
    -- SA-MP player id in m_nColour (verified against sampGetPlayerIdByCharHandle
    -- on the BLIP_CHAR rows, which use the same convention). m_nBlipSize is what
    -- identifies a trace as SA-MP's rather than the game's, since
    -- CRadar::SetCoordBlip hardcodes size 1 and only ChangeBlipScale moves it.
    --
    -- Replaces the old playerMarkers/onMarkersSync path, so nothing here needs a
    -- SA-MP event handler to have fired. Visibility still comes from the colour
    -- alpha in renderPlayer, exactly as it does for the streamed players above -
    -- the trace only supplies the id and the position.
    if radarTrace == nil then
        return
    end
    for i = 0, MAX_RADAR_TRACES - 1 do
        local icon = radarTrace[i]
        if bit.band(icon.m_Flags1, RADAR_FLAGS1.TRACKING) ~= 0 and icon.m_nBlipSprite == RADAR_SPRITE_NONE then
            local _, _, display, blipType = calculateRadarFlags(icon.m_Flags1, icon.m_Flags2)
            -- tonumber: m_nColour is uint32 cdata and capturedIds is keyed by
            -- the plain ids getVisiblePlayers returns. A cdata key is the cdata
            -- object, so the raw field matched nothing - not the streamed
            -- players above it, and not even another trace for the same id.
            local id = tonumber(icon.m_nColour)
            if blipShowsOnRadar(display) and blipType == BLIP_COORD
               and traceIsPlayerMarker(icon) and not capturedIds[id] then
                capturedIds[id] = true
                renderPlayer(drawList, scrollX, scrollY, windowPos, name,
                    icon.m_vPosition.x, icon.m_vPosition.y, icon.m_vPosition.z,
                    safeGetPlayerColor(id))
            end
        end
    end
end

-- static compass anchor points: hoisted out of fastmapCompass, which used
-- to rebuild this table (and 4 sub-tables) every frame per map window
local compassPoints = {
    {x = 0.0, y = 999999.0, label = 'N'},
    {x = 999999.0, y = 0.0, label = 'E'},
    {x = -999999.0, y = 0.0, label = 'W'},
    {x = 0.0, y = -999999.0, label = 'S'}
}

local function fastmapCompass(drawList, scrollX, scrollY, windowPos, name)
    local mapData = customMapData[name]
    local size = mapData.sizes.Compass[0]
    local borderSize = mapData.borderSizes.Compass[0]
    local half = size * 0.8

    -- Floor the box at the glyph it has to hold. The size above no longer
    -- tracks the zoom, but it is still a user setting and the label is still
    -- drawn at whatever the current font measures - which changes with the UI
    -- scale and on every font-atlas rebuild. Measured from "W", the widest of
    -- the four labels, so all four boxes stay the same size.
    -- The label is drawn with the map's OWN face at a size derived from the
    -- marker, so neither the box nor the glyph depends on the menu font any
    -- more. Previously both came from CalcTextSize on whatever font ImGui had
    -- pushed - the menu face - so moving the UI scale slider resized the
    -- compass, and a font-atlas rebuild moved it again.
    local overlayFont = fontData and fontData.mapOverlay and fontData.mapOverlay.ptr

    -- The label needs a readable floor of its own. Deriving it purely from the
    -- marker size made it ~3px on the mini map, where the compass marker is
    -- small; the old code looked right only because it borrowed the MENU font,
    -- which is exactly the coupling being removed. COMPASS_LABEL_PX is a design
    -- size scaled by the resolution factor the entry publishes - so it grows
    -- with the display and with nothing else.
    local COMPASS_LABEL_PX = 13.0
    local labelPx = math.max(size * 0.6, COMPASS_LABEL_PX * (mapOverlayFactor or 1.0))

    local labelW, labelH
    if overlayFont then
        local m = overlayFont:CalcTextSizeA(labelPx, 9999.0, 0.0, "W")
        labelW, labelH = m.x, m.y
    else
        local m = imgui.CalcTextSize("W")   -- first frames, before the atlas exists
        labelW, labelH = m.x, m.y
    end

    local minHalf = math.max(labelW, labelH) / 2 + borderSize + 2
    if half < minHalf then
        half = minHalf
    end

    local compass = compassPoints
    for i = 1, #compass do
        local c = compass[i]
        local mapX, mapY = convertGameCoordsToImGuiMapCoords(c.x, c.y, nil, nil, mapData.zoom[0])
        local x = mapX - scrollX + windowPos.x
        local y = mapY - scrollY + windowPos.y
        local left, top = calculateEdgeOfScreen(windowPos, half, x - half, y - half)
        local right = left + (half * 2)
        local bottom = top + (half * 2)
        drawList:AddRectFilled(imgui.ImVec2(left, top), imgui.ImVec2(right, bottom), imgui.GetColorU32Vec4(imgui.ImVec4(0, 0, 0, 0.6)), borderSize)
        drawList:AddRect(imgui.ImVec2(left, top), imgui.ImVec2(right, bottom), imgui.GetColorU32Vec4(imgui.ImVec4(1, 1, 1, 1)), 3.0, 0, borderSize)
        local white = imgui.GetColorU32Vec4(imgui.ImVec4(1, 1, 1, 1))
        if overlayFont then
            local ts = overlayFont:CalcTextSizeA(labelPx, 9999.0, 0.0, c.label)
            drawList:AddTextFontPtr(overlayFont, labelPx,
                imgui.ImVec2(left + half - (ts.x / 2) + 1, top + half - (ts.y / 2)),
                white, c.label)
        else
            local ts = imgui.CalcTextSize(c.label)
            drawList:AddText(imgui.ImVec2(left + half - (ts.x / 2) + 1,
                top + half - (ts.y / 2)), white, c.label)
        end
    end
end

local function fastmapMainPlayer(drawList, mapX, mapY, scrollX, scrollY, windowPos, name)
    local mapData = customMapData[name]
    local borderSize = mapData.borderSizes.MainPlayer[0]
    local size = mapData.sizes.MainPlayer[0]
    local screenX = mapX - scrollX + windowPos.x
    local screenY = mapY - scrollY + windowPos.y

    screenX, screenY = calculateEdgeOfScreen(windowPos, size / 2, screenX, screenY)

    local selfColor = colors.convertColor(clr_GREY, true, false)
    local headingRad = -math.rad(getCharHeading(PLAYER_PED) + 90)
    if currentMapRotationEnabled then
        headingRad = headingRad + getGameRadarOrientation()
    end

    local cos_a = math.cos(headingRad)
    local sin_a = math.sin(headingRad)
    local function rot(x, y)
        return x * cos_a - y * sin_a, x * sin_a + y * cos_a
    end

    local L = size * 1.0
    local B = size * 1.0
    local W = size * 1.0

    local tipX, tipY = rot(L, 0)
    local leftX, leftY = rot(-B, -W)
    local rightX, rightY = rot(-B, W)

    local p1 = imgui.ImVec2(screenX + tipX, screenY + tipY)
    local p2 = imgui.ImVec2(screenX + leftX, screenY + leftY)
    local p3 = imgui.ImVec2(screenX + rightX, screenY + rightY)

    drawList:AddTriangleFilled(
        p1, p2, p3,
        imgui.GetColorU32Vec4(imgui.ImVec4(selfColor.r, selfColor.g, selfColor.b, 0.95))
    )
    drawList:AddTriangle(
        p1, p2, p3,
        imgui.GetColorU32Vec4(imgui.ImVec4(0, 0, 0, 1.0)),
        borderSize
    )
end

-- CHud::DrawRadar's aircraft chrome, the two pieces it draws around the radar
-- before the blips go down: the altimeter (in a plane, in a heli, or under a
-- parachute) and the roll ring (in a plane only).
--
-- Every offset below is a fraction of the game's own radar rect. That rect is
-- design-space x 36..138 and y 24..108 measured up from the bottom - the four
-- SPRITE_RADAR_DISC quadrants in DrawRadar - so 102 x 84. Working in fractions
-- of it is what lets the same layout land on a MiniMap of any size.
local RADAR_DESIGN_W, RADAR_DESIGN_H = 102, 84

-- Vortex (MODEL_VORTEX, defined with the radar-range port above) is a plane by
-- vehicle type but a hovercraft in practice, and DrawRadar excludes it from the
-- ring and from the heli branch of the altimeter by model.
local WEAPON_PARACHUTE = 46

-- CEntity::m_matrix (CPlaceable + 0x14) points at a CMatrix, whose vectors are
-- RwMatrix-shaped: right at 0x00, forward at 0x10, up at 0x20, each followed by
-- a 4-byte filler word. right.z is therefore 0x08 (float index 2) and up.z is
-- 0x28 (float index 10).
local function getVehicleRollAngle(car)
    local pVeh = getCarPointer(car)
    if pVeh == nil or pVeh == 0 then
        return nil
    end
    local matrix = ffi.cast("uint32_t*", pVeh + 0x14)[0]
    if matrix == 0 then
        return nil
    end
    local m = ffi.cast("float*", matrix)
    -- DrawRadar rotates the ring by `PI - atan2(-right.z, up.z)`, and
    -- DrawRotatingRadarSprite's angle runs counter-clockwise on screen (its
    -- vertices are sin/cos with y down). So the rotation away from the level
    -- baseline of PI is atan2(-right.z, up.z) CLOCKWISE - which is what a
    -- positive angle already means in ImGui's y-down space, so it is used as-is.
    return math.atan2(-m[2], m[10])
end

local function fastmapFlightControls(drawList, windowPos, name)
    -- Radar chrome, not map content: the game draws it around the radar and
    -- never on the pause map.
    if name ~= "MiniMap" or MOONDEV or not doesCharExist(PLAYER_PED) then
        return
    end

    local car = getPlayerVehicle()
    local model = car ~= nil and getCarModel(car) or nil

    local isPlane = model ~= nil and isThisModelAPlane(model)
    local isHeli  = model ~= nil and isThisModelAHeli(model)
    -- `vehicle && (IsSubPlane() || IsSubHeli() && model != VORTEX) || parachute`
    -- - C++ precedence puts the parachute test outside the vehicle test, and
    -- leaves a Vortex that reports as a plane with an altimeter.
    local showAltimeter = (car ~= nil and (isPlane or (isHeli and model ~= MODEL_VORTEX)))
        or getCurrentCharWeapon(PLAYER_PED) == WEAPON_PARACHUTE
    local showRing = car ~= nil and isPlane and model ~= MODEL_VORTEX

    if not (showAltimeter or showRing) then
        return
    end

    local mapData = customMapData[name]
    local w, h = mapData.childSize.x, mapData.childSize.y
    local borderSize = menu[name].borderSize[0]
    local accent = FastMap.MiniMapBorderColor

    if showAltimeter then
        -- The game parks the altimeter OUTSIDE the radar, in the gap to its
        -- left (design x 20..30, with the 20-wide height line overhanging to
        -- 15..35). Our map has no outside - anything drawn there is cut by the
        -- window clip - so the same bar goes just inside the left edge, keeping
        -- the game's proportions: 10 wide, inset by the same 6 that separates
        -- it from the radar, and 4 short of the radar at top and bottom.
        local trackX0 = windowPos.x + w * (6 / RADAR_DESIGN_W)
        local trackX1 = trackX0 + w * (10 / RADAR_DESIGN_W)
        local trackY0 = windowPos.y + h * (4 / RADAR_DESIGN_H)
        local trackY1 = windowPos.y + h - h * (4 / RADAR_DESIGN_H)
        local rounding = (trackX1 - trackX0) / 2
        local outline = math.max(1.0, borderSize / 2)

        drawList:AddRectFilled(
            imgui.ImVec2(trackX0, trackY0),
            imgui.ImVec2(trackX1, trackY1),
            imgui.GetColorU32Vec4(imgui.ImVec4(10 / 255, 10 / 255, 10 / 255, 100 / 255)),
            rounding
        )
        -- nil, not 0, for rounding_corners: mimgui only substitutes its
        -- ImDrawCornerFlags_All default when the argument is absent, and 0 is
        -- truthy in Lua, so passing it keeps every corner square.
        drawList:AddRect(
            imgui.ImVec2(trackX0, trackY0),
            imgui.ImVec2(trackX1, trackY1),
            imgui.GetColorU32Vec4(imgui.ImVec4(accent.x, accent.y, accent.z, 0.85)),
            rounding,
            nil,
            outline
        )

        -- The scale switches range at 200: below that the bar spans 0..200m so
        -- low flying still reads, above it 0..950m.
        local _, _, z = getCharCoordinates(PLAYER_PED)
        if car ~= nil then
            _, _, z = getCarCoordinates(car)
        end
        local ceiling = z <= 200.0 and 200.0 or 950.0
        local fraction = z / ceiling
        if fraction < 0 then fraction = 0 elseif fraction > 1 then fraction = 1 end

        local lineThickness = math.max(1.0, h * (2 / RADAR_DESIGN_H))
        local lineY = trackY1 - fraction * ((trackY1 - trackY0) - lineThickness)
        local lineHalfW = w * (10 / RADAR_DESIGN_W) -- half of the game's 20-wide marker
        local lineCX = (trackX0 + trackX1) / 2

        drawList:AddRectFilled(
            imgui.ImVec2(lineCX - lineHalfW, lineY - lineThickness),
            imgui.ImVec2(lineCX + lineHalfW, lineY),
            imgui.GetColorU32Vec4(imgui.ImVec4(200 / 255, 200 / 255, 200 / 255, 200 / 255)),
            lineThickness / 2
        )
    end

    if showRing then
        local roll = getVehicleRollAngle(car)
        if roll == nil then
            return
        end

        -- The game's ring is a sprite 1.53x the radar's own width, sitting
        -- around it. Inscribed instead, for the same reason the altimeter moved
        -- inside, and rebuilt from primitives: a rotating tick ring reads the
        -- bank angle the same way the sprite does, and matches the rest of the
        -- map's flat style rather than a lifted texture.
        local cx = windowPos.x + w / 2
        local cy = windowPos.y + h / 2
        local radius = math.min(w, h) * 0.42
        local tickWidth = math.max(1.0, borderSize / 2)

        drawList:AddCircle(
            imgui.ImVec2(cx, cy), radius,
            imgui.GetColorU32Vec4(imgui.ImVec4(accent.x, accent.y, accent.z, 0.35)),
            48,
            tickWidth
        )

        -- Twelve ticks rotated with the aircraft, the one at the top of the
        -- ring drawn long and bright as the roll marker: level flight puts it
        -- under the fixed index below, banking swings it away by the bank angle.
        for tick = 0, 11 do
            local a = roll + tick * (math.pi / 6)
            local ux, uy = math.sin(a), -math.cos(a)
            local isMarker = tick == 0
            local inner = radius * (isMarker and 0.78 or 0.90)
            drawList:AddLine(
                imgui.ImVec2(cx + ux * inner, cy + uy * inner),
                imgui.ImVec2(cx + ux * radius, cy + uy * radius),
                imgui.GetColorU32Vec4(imgui.ImVec4(
                    isMarker and accent.x or 1.0,
                    isMarker and accent.y or 1.0,
                    isMarker and accent.z or 1.0,
                    isMarker and 0.95 or 0.4
                )),
                isMarker and (tickWidth * 2) or tickWidth
            )
        end

        -- Fixed index at the top of the ring - the reference the marker rolls
        -- against, so the bank angle is readable rather than just animated.
        local indexHalf = radius * 0.07
        local indexTop = cy - radius - indexHalf * 2
        drawList:AddTriangleFilled(
            imgui.ImVec2(cx, cy - radius),
            imgui.ImVec2(cx - indexHalf, indexTop),
            imgui.ImVec2(cx + indexHalf, indexTop),
            imgui.GetColorU32Vec4(imgui.ImVec4(1, 1, 1, 0.9))
        )
    end
end

local function renderMap(name)
    local mapData = customMapData[name]
    imgui.SetCursorPos(imgui.ImVec2(0, 0))
    imgui.PushStyleVarVec2(imgui.StyleVar.ItemSpacing, windowSpacing)
    if imgui.BeginChild("MapScrollRegion", mapData.childSize, false, imgui.WindowFlags.NoScrollbar + imgui.WindowFlags.NoScrollWithMouse) then
        local childStartPos = imgui.GetCursorPos()
        local playerX, playerY, playerZ = getCharCoordinates(PLAYER_PED)
        if name == "MiniMap" then
            if not FastMap.FixedNorth[0] then
                currentMapRotationEnabled = true
                currentMapRotationCenterX = playerX
                currentMapRotationCenterY = playerY
            else
                currentMapRotationEnabled = false
                currentMapRotationCenterX, currentMapRotationCenterY = nil, nil
            end
        end
        local pendingScrollX, pendingScrollY = fastmapZoomAndDrag(name)

        local drawList = imgui.GetWindowDrawList()
        local windowPos = imgui.GetWindowPos()
        local borderSize = menu[name].borderSize[0]
        local mapX, mapY = convertGameCoordsToImGuiMapCoords(playerX, playerY, playerX, playerY, mapData.zoom[0])

        -- Centring runs after the zoom/drag and overrides it when it fires.
        local centredScrollX, centredScrollY = fastmapCenterOnPlayer(mapX, mapY, name)
        if centredScrollX ~= nil then
            pendingScrollX, pendingScrollY = centredScrollX, centredScrollY
        end

        -- The scroll everything below draws from. It has to be the scroll that
        -- was just REQUESTED, never imgui.GetScrollX(): SetScrollX sets a
        -- target that ImGui applies at the next BeginChild, so GetScrollX still
        -- returns the outgoing value for the rest of this frame. Drawing the
        -- new zoom against the outgoing scroll is what threw the map into the
        -- ocean (zoom out) or over San Fierro (zoom in) for one frame per wheel
        -- step - see the note above fastmapZoomAndDrag.
        local scrollX = pendingScrollX or imgui.GetScrollX()
        local scrollY = pendingScrollY or imgui.GetScrollY()

        setWayPointOnMap(scrollX, scrollY, windowPos, name)

        drawList:PushClipRect(imgui.ImVec2(windowPos.x + (borderSize / 2), windowPos.y + (borderSize / 2)), imgui.ImVec2(windowPos.x + mapData.childSize.x - (borderSize / 2), windowPos.y + mapData.childSize.y - (borderSize / 2)), false)
        fastmapRenderMap(drawList, scrollX, scrollY, windowPos, name)
        fastmapGangzones(drawList, scrollX, scrollY, windowPos, name)
        -- The GPS route, inside the map clip rect: over the tiles and the
        -- gangzones, under every blip. A shop icon you are navigating to must
        -- never end up beneath the line pointing at it.
        gps().renderRouteLayer(drawList, scrollX, scrollY, windowPos, name)
        drawList:PopClipRect()
        drawList:PushClipRect(imgui.ImVec2(windowPos.x - borderSize, windowPos.y - borderSize), imgui.ImVec2(windowPos.x + mapData.childSize.x + borderSize, windowPos.y + mapData.childSize.y + borderSize), false)
        -- Overlay stack, bottom to top. CRadar::DrawBlips fixes part of this
        -- order and the rest is ours:
        --   compass    - the game draws its (N) blip before every trace
        --   vehicles   - background clutter, and the layer least worth reading
        --   icons      - the sprite pass, itself ordered by DisplayThisBlip
        --                priority (locations, other, contacts, then waypoint)
        --   players    - above the icons: a player moves and a shop does not
        --   mainPlayer - you, over everyone else
        --   coordBlips - server checkpoints, and
        --   checkpoints  the CCheckpoints array, both on top so the thing you
        --                are navigating to is never buried. The game draws
        --                these FIRST (DrawBlips runs isSprite = false before
        --                isSprite = true); this is a deliberate inversion.
        fastmapCompass(drawList, scrollX, scrollY, windowPos, name)
        fastmapVehicles(drawList, scrollX, scrollY, windowPos, name)
        fastmapIcons(drawList, scrollX, scrollY, windowPos, name)
        fastmapPlayers(drawList, scrollX, scrollY, windowPos, name)
        fastmapMainPlayer(drawList, mapX, mapY, scrollX, scrollY, windowPos, name)
        fastmapCoordBlips(drawList, scrollX, scrollY, windowPos, name)
        fastmapCheckpoints(drawList, scrollX, scrollY, windowPos, name)
        -- Radar chrome last. The game draws it under the blips instead, but it
        -- can afford to: its altimeter sits outside the radar where nothing
        -- overlaps. Ours is inside the map, so it has to be on top to stay
        -- readable.
        fastmapFlightControls(drawList, windowPos, name)
        drawList:PopClipRect()

        if name == "MiniMap" then
            currentMapRotationEnabled = false
            currentMapRotationCenterX, currentMapRotationCenterY = nil, nil
        end

        imgui.SetCursorPos(childStartPos)
        local contentWidth = (baseSize[0] * mapData.zoom[0]) * (12 + 2 * mapOuterMarginSizeInTiles)
        imgui.Dummy(imgui.ImVec2(contentWidth, contentWidth))
    end
    imgui.EndChild()
    imgui.PopStyleVar()
end

-- Public surface: only the entry-facing wiring points (the entry's
-- renderFunctions table and the icon-size calls). Everything else in this
-- file is a module-local helper.
M.ICONS_ATLAS = ICONS_ATLAS
M.fastmapIconSizesUpdate = fastmapIconSizesUpdate
M.renderMap = renderMap
M.getCheckpoint = getCheckpoint

-- Projection, exported for autobind.gps so the route polyline and the blips
-- cannot drift apart: there is one world -> map-content transform and it is
-- this one.
--
-- The non-rotating converter plus the raw orientation are exported rather than
-- convertGameCoordsToImGuiMapCoords itself on purpose. That function calls
-- getGameRadarOrientation per point, which reaches into CCamera through FFI; a
-- 500-point route would make that call 500 times per window per frame. Callers
-- that transform many points at once hoist the angle with mapRotation() +
-- getGameRadarOrientation() and rotate the points themselves.
M.convertGameToImGuiMapCoords = convertGameToImGuiMapCoords
M.getGameRadarOrientation = getGameRadarOrientation

-- The rotation state renderMap set for the window it is currently drawing:
-- enabled, and the world position to rotate about. Only meaningful while
-- renderMap is on the stack (it clears this again on the way out).
function M.mapRotation()
    return currentMapRotationEnabled, currentMapRotationCenterX, currentMapRotationCenterY
end

return M
