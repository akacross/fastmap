--[[
    fastmap.fastmap - the FastMap/MiniMap renderer. Module-local throughout;
    the entry reaches the surface through M (renderMap,
    fastmapIconSizesUpdate). Shared map state (customMapData, FastMap,
    baseSize, menu, imguiTextures, ...) lives in the entry as globals, read
    at call time. `imgui` is required here (the entry binds it as a local).
]]

local ffi = require('ffi')
local imgui = require('akacross.mimgui')
local atlasRect = require('akacross.textures').atlasRect
-- The game's own radar state (visibility, range, draw mode). A leaf.
local radarM = require('fastmap.radar')
-- The detail tiles drawn over the overview when zoomed in (a leaf; the entry
-- sets it up and pumps it).
local tilesM = require('fastmap.tiles')

local M = { _VERSION = '0.6.12' }

-- Loaded after this module: resolved on first use.
local captureM
local function capture()
    captureM = captureM or require('fastmap.capture')
    return captureM
end

-- gps requires this module back (the projection helpers): resolved lazily.
local gpsM
local function gps()
    gpsM = gpsM or require('fastmap.gps')
    return gpsM
end

-- The overview ("map" or "mapHD") the last render drew: the other one is in
-- no frame from then on (M.lastOverview).
local lastOverview

-- MiniMap rotate-with-camera state, set per frame by renderMap.
local currentMapRotationEnabled = false
local currentMapRotationCenterX, currentMapRotationCenterY = nil, nil
-- Inset for edge-pinned markers while renderMap runs, so they sit on the inner
-- rounded frame, not the square corner.
local currentFrameInset = 0

-- The radar's state for the MiniMap frame being drawn, set at the top of
-- renderMap; full-map values while the full map (the pause map) draws.
--   miniRange  world radius of the mini map circle: CRadar::m_radarRange
--              times the eased zoom preset (short-range test, blip alpha).
--   mapDrawn   CRadar::DrawMap's mapShouldDrawn - outside, not blips-only.
--   blipsOnly  Display > Radar Mode: Blips Only.
--   drawTint   white at the window's style alpha, for textures drawn with a
--              literal white (GetColorU32Vec4 colours get the alpha already).
--   mapTint    the map image's own: the Style tab's brightness and opacity
--              on top of that alpha (icons keep drawTint).
local miniRange = radarM.RADAR_MIN_RANGE
local mapDrawn, blipsOnly = true, false
local WHITE_U32 = 0xFFFFFFFF
local drawTint = WHITE_U32
local mapTint = WHITE_U32

-- This map's slice of the entry's Style table; nil before the entry builds it
-- (readers fall back to the original look).
local function styleOf(name)
    local st = Style
    return st and st[name]
end

-- ReSAMP's own arrays on 64-bit: a real pointer in each trace, bytes for the zones in use
local platform = require('akacross.platform')
local game = platform.game
ffi.cdef((([[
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
        uint16_t    _padCounter;
        float       m_fSphereRadius;
        uint16_t    m_nBlipSize;
        uint16_t    _padSize;
        /* ILP32: the game's union is a CEntryExit* / pool index, both 4 bytes.
           A host pointer here (moondev's 64-bit LuaJIT) inflates the union to
           8 bytes, sizeof becomes 48 instead of VALIDATE_SIZE 0x28, and every
           trace after slot 0 is read from the wrong offset. uint32 matches
           the in-game layout on both 32- and 64-bit; FastMap never dereferences
           this field (SA-MP never creates interior-door blips). */
        ENTRY_EXIT  m_EntryExitPoolInd;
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
		LISTED iIsListed[1024];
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
]]):gsub('ENTRY_EXIT', game and 'void*' or 'uint32_t'):gsub('LISTED', game and 'uint8_t' or 'int')))

local checkpointsBase = platform.ptr("struct stCheckpoint*", 0xC7F158)
local function getCheckpoint(index) 
    if index >= 0 and index < 32 then 
        return checkpointsBase[index]
    end 
end

local ICONS_ATLAS = {
    -- 4096x128: power-of-two, or D3D9 decompresses and rescales the mipmapped
    -- texture at load. Icons sit top-left (x <= 4091, y <= 65); UVs are x/W,
    -- y/H, so these equal the loaded texture's size for either file.
    atlas_sizes = { { 4096, 128 } },
    cell_size = { 64, 64 },
    padding = 2,
    first_id = 2,
}

-- The compass is not map content: its points sit at +/-999999, pinned to the
-- window edge at every zoom, and its label is drawn at the font's own size. So
-- it is sized at a fixed reference zoom, not the map's.
local COMPASS_REFERENCE_ZOOM = 3.0

-- The MiniMap's zoom follows the radar range each frame; its markers do not
-- (the game draws blips at a fixed 8 design px, CRadar::DrawRadarSprite).
local MINIMAP_ICON_ZOOM = 1.0

local function fastmapIconSizesUpdate(mapName)
    local mapData = customMapData[mapName]
    for key, value in pairs(mapData.sizes) do
        local zoom = mapData.zoom[0]
        if mapName == "MiniMap" then
            zoom = MINIMAP_ICON_ZOOM
        elseif key == "Compass" then
            zoom = COMPASS_REFERENCE_ZOOM
        end
        -- Per-map scale and sizes, guarded for an older settings file.
        local scale, sizes = FastMap.IconScale[0], FastMap.IconSizes
        if mapName == "MiniMap" then
            if FastMap.MiniMapIconScale then scale = FastMap.MiniMapIconScale[0] end
            if FastMap.MiniMapIconSizes then sizes = FastMap.MiniMapIconSizes end
        end
        value[0] = sizes[key][0] * (zoom * scale)
    end
end

-- Scratch vectors for the per-marker draws: ImGui takes ImVec2/ImVec4 by
-- value, so one set serves every marker (valid until the next call fills
-- them). One table, not seven locals: this chunk is at Lua's 200-local
-- limit. mark.timed and mark.arrow are added further down.
local mark = {v1 = imgui.ImVec2(0, 0), v2 = imgui.ImVec2(0, 0), v3 = imgui.ImVec2(0, 0), v4 = imgui.ImVec2(0, 0),
              c = imgui.ImVec4(0, 0, 0, 0),
              drawn = {}, pass = 0,   -- refreshPlayers: SA-MP id -> the scan that took it
              -- fastmapPlayers' roster of the players the server shows (PLAYER_REFRESH_MS)
              -- (marker: trace slot -> the player id it was found to mark, or false)
              plr = {n = 0, id = {}, ped = {}, trace = {}, color = {}, marker = {}, at = -math.huge},
              -- renderMap's rotation, read once per draw (getGameRadarOrientation)
              orientCaching = false, orient = nil,
              -- fastmapVehicles' snapshot of the empty vehicles (VEHICLE_REFRESH_MS)
              veh = {n = 0, x = {}, y = {}, z = {}, c = {}, big = {}, at = -math.huge},
              -- the last pass's window name -> a shown turf flashes
              zonesFlash = {},
              -- what the last MiniMap draw showed (M.minimapHz)
              still = {},
              -- renderSpriteBlip: sprite id -> its atlas UV rect {u0, v0, u1, v1}, or false
              rects = {},
              -- Dummy's size. One ImVec2, rewritten, instead of one a draw.
              sz = imgui.ImVec2(0, 0),
              -- renderMap's child start per map, fastmapRenderMap's cursor
              -- and window size, centerToMapPosition's window size: filled
              -- from number getters instead of a new ImVec2 per call
              childStart = {}, cp0 = imgui.ImVec2(0, 0), ws = imgui.ImVec2(0, 0),
              wsCentre = imgui.ImVec2(0, 0), origin = imgui.ImVec2(0, 0)}
function mark.sv(v, x, y) v.x, v.y = x, y; return v end
-- Label sizes memoised per face and px (the compass measured five a frame).
do
    local ok, textsize = pcall(require, 'akacross.textsize')
    mark.textsize = ok and type(textsize) == 'table' and textsize or {
        size = function(font, px, text)
            local m = font:CalcTextSizeA(px, 9999.0, 0.0, text)
            return m.x, m.y
        end,
        flush = function() end,
    }
    -- fonts are rebuilt with the UI scale: forget their sizes then
    local okScale, scale = pcall(require, 'akacross.scale')
    if okScale and type(scale) == 'table' and scale.onRebuild then scale.onRebuild(mark.textsize.flush) end
end
function mark.u32(r, g, b, a)
    local c = mark.c
    c.x, c.y, c.z, c.w = r, g, b, a
    return imgui.GetColorU32_Vec4(c)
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
    -- CCamera (0x514970) faults before the world exists (connect or spawn
    -- screen) and on moondev (game addresses are zero-filled).
    if MOONDEV or not doesCharExist(PLAYER_PED) then
        return 0, 0, 0, 0, 0, 0
    end
    if game then
        local sx, sy, sz, tx, ty, tz = game.getCameraTarget(range or 15.0, 0, 0, 0)
        return tx, ty, tz, sx, sy, sz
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
    -- The camera cannot move within renderMap: read once per draw.
    if mark.orient then return mark.orient end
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
    if mark.orientCaching then mark.orient = rad end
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
        -- Rotated in place: no ImVec2 per projected point.
        return centerMapX + relX * cos_a - relY * sin_a, centerMapY + relX * sin_a + relY * cos_a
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

-- ---------------------------------------------------------------------------
-- Map frame shape
--
-- ImGui clips to rectangles only, so the quads that reach a rounded or round
-- frame are cut against its outline and re-emitted as triangle fans (a draw
-- list cannot erase what spills). The border is stroked here too, from the
-- same outline: ImGui has no circular window, and its rounded rect is a
-- 12-point polygon. The window's own WindowBorderSize and WindowRounding are
-- held at 0. Shapes: rectangle (rounding 0), rounded rect, inscribed circle.
-- ---------------------------------------------------------------------------
-- Segment counts keep a chord's sag, r*(1 - cos(pi/n)), under a fixed number
-- of pixels (ImGui's own rule, ImDrawList::_CalcCircleAutoSegmentCount).
local SHAPE_RECT, SHAPE_ROUND, SHAPE_CIRCLE = 0, 1, 2
local PI = math.pi

-- A sixth of a pixel: below the anti-aliased edge drawn over it.
local ARC_MAX_ERROR = 0.15
local MAX_CORNER_SEGS = 48
local MAX_CIRCLE_SEGS = 196
-- Both outline buffers take the larger shape: a full circle, or a rounded rect
-- (four arcs of MAX_CORNER_SEGS + 1 points; outlineArc includes both ends).
local MAX_OUTLINE = math.max(4 * (MAX_CORNER_SEGS + 1), MAX_CIRCLE_SEGS)

-- Segments for a FULL circle of radius r.
local function circleSegs(r)
    local s = MAX_CIRCLE_SEGS
    if r > ARC_MAX_ERROR then
        s = math.ceil(PI / math.acos(1 - ARC_MAX_ERROR / r))
    end
    if s < 12 then s = 12 end
    if s > MAX_CIRCLE_SEGS then s = MAX_CIRCLE_SEGS end
    return s
end

-- A quarter of the same curve, so a corner and a circle of equal radius are cut
-- equally smooth. Clamped on its own.
local function cornerSegs(r)
    local s = math.ceil(circleSegs(r) / 4)
    if s < 3 then s = 3 end
    if s > MAX_CORNER_SEGS then s = MAX_CORNER_SEGS end
    return s
end

-- The frame of the map being drawn: the outline content is cut against, the
-- outline the border is stroked from, and the strips a scissor-only layer is
-- held in. renderMap fills it before the layer passes, resets it after.
-- Outlines wind clockwise in screen space (y down): AddConvexPolyFilled's
-- fringe goes outward for that, and the cutter's inside test assumes it.
local mapRound = {
    shape = SHAPE_RECT,
    x1 = 0, y1 = 0, x2 = 0, y2 = 0,
    r = 0,                              -- corner radius, SHAPE_ROUND
    cx = 0, cy = 0, cr = 0,             -- centre and radius, SHAPE_CIRCLE
    -- Anything inside this box is inside the outline: plain scissor, no cut.
    fx1 = 0, fy1 = 0, fx2 = 0, fy2 = 0,
    n = 0, px = {}, py = {},            -- content outline
    fn = 0,                             -- frame outline, in frameVerts
    bandCount = 0,
    bands = {},
}
for i = 1, 12 do mapRound.bands[i] = {0, 0, 0, 0} end

-- The frame outline in Lua arrays, copied into this for AddPolyline (a
-- contiguous ImVec2*).
local framePx, framePy = {}, {}
local frameVerts = ffi.new('ImVec2[?]', MAX_OUTLINE)

local function outlineArc(px, py, n, cx, cy, r, a0, a1, segs)
    for i = 0, segs do
        local a = a0 + (a1 - a0) * i / segs
        n = n + 1
        px[n], py[n] = cx + math.cos(a) * r, cy + math.sin(a) * r
    end
    return n
end

local function outlineRoundRect(px, py, x1, y1, x2, y2, r, segs)
    if r <= 0 then
        px[1], py[1] = x1, y1
        px[2], py[2] = x2, y1
        px[3], py[3] = x2, y2
        px[4], py[4] = x1, y2
        return 4
    end
    local n = outlineArc(px, py, 0, x1 + r, y1 + r, r, PI, PI * 1.5, segs)
    n = outlineArc(px, py, n, x2 - r, y1 + r, r, PI * 1.5, PI * 2, segs)
    n = outlineArc(px, py, n, x2 - r, y2 - r, r, 0, PI * 0.5, segs)
    return outlineArc(px, py, n, x1 + r, y2 - r, r, PI * 0.5, PI, segs)
end

local function outlineCircle(px, py, cx, cy, r, segs)
    for i = 1, segs do
        local a = (i - 1) * 2 * PI / segs
        px[i], py[i] = cx + math.cos(a) * r, cy + math.sin(a) * r
    end
    return segs
end

local function addBand(x1, y1, x2, y2)
    local i = mapRound.bandCount + 1
    if i > #mapRound.bands or x2 <= x1 or y2 <= y1 then return end
    local b = mapRound.bands[i]
    b[1], b[2], b[3], b[4] = x1, y1, x2, y2
    mapRound.bandCount = i
end

-- Corner radius for the named map, clamped to half the window.
local function mapFrameRounding(name, w, h)
    local cfg = (name == "MiniMap") and FastMap.MiniMapRounding or FastMap.Rounding
    local r = (cfg and cfg[0]) or 0
    local capW, capH = w * 0.5, h * 0.5
    if r > capW then r = capW end
    if r > capH then r = capH end
    if r < 0 then r = 0 end
    return r
end

local function mapFrameCircle(name)
    local cfg = (name == "MiniMap") and FastMap.MiniMapCircle or FastMap.Circle
    return cfg ~= nil and cfg[0] == true
end

-- The border straddles the window edge: content starts half a border inside.
local function mapFrameInset(_, borderSize)
    return borderSize * 0.5
end

-- Strips of the circle, for scissor-only layers: each as wide as its outer edge
-- allows, so it never carries anything outside the shape.
local function circleBands(cx, cy, r, shrink)
    local steps = math.ceil(r / 30)
    if steps < 3 then steps = 3 elseif steps > 5 then steps = 5 end
    local k = steps * 2
    for i = 0, k - 1 do
        local yA = cy - r + 2 * r * i / k
        local yB = cy - r + 2 * r * (i + 1) / k
        local dy = math.max(math.abs(yA - cy), math.abs(yB - cy)) / r
        local w = 1 - dy * dy
        w = w > 0 and r * math.sqrt(w) * shrink or 0
        addBand(cx - w, yA, cx + w, yB)
    end
end

-- Strips of a rounded rect: one for the straight sides, then steps down each
-- corner, one per 12 px of radius (a default corner stays one strip).
local function roundRectBands(x1, y1, x2, y2, r, shrink)
    addBand(x1, y1 + r, x2, y2 - r)
    if r <= 0 then return end
    local steps = math.ceil(r / 12)
    if steps < 1 then steps = 1 elseif steps > 4 then steps = 4 end
    for k = 0, steps - 1 do
        local dTop, dBot = r * k / steps, r * (k + 1) / steps
        -- Widest point of the strip, taken off the arc at its outer edge.
        local h = (r - dTop) / r
        local side = r - r * math.sqrt(math.max(0, 1 - h * h)) * shrink
        addBand(x1 + side, y1 + dTop, x2 - side, y1 + dBot)
        addBand(x1 + side, y2 - dBot, x2 - side, y2 - dTop)
    end
end

-- Radius of the content circle for a w x h window: the circle frame's own, or
-- the inscribed circle of any other shape. The mini map's radius-to-range
-- scale is measured against it (on a round frame the rim is radar range away).
local function contentRadius(w, h, inset)
    local bleed = inset < 0.5 and inset or 0.5
    local r = (w < h and w or h) * 0.5 - (inset - bleed)
    if r < 1 then r = 1 end
    return r
end

-- Build the frame for a window at (x, y), w by h, `inset` of border inside: the
-- content outline (inset; tiles and turfs are cut to it) and the frame outline
-- (on the edge; the border is stroked from it).
local function buildMapRound(x, y, w, h, inset, rounding, circle)
    -- Half a pixel of overlap with the border, or a hairline of background
    -- shows between content and stroke; never more than the inset.
    local bleed = inset < 0.5 and inset or 0.5
    local pad = inset - bleed
    local x1, y1, x2, y2 = x + pad, y + pad, x + w - pad, y + h - pad

    mapRound.x1, mapRound.y1, mapRound.x2, mapRound.y2 = x1, y1, x2, y2
    mapRound.bandCount = 0
    mapRound.n, mapRound.fn = 0, 0

    if circle then
        -- Inscribed: the radius comes off the SHORT side, so a non-square
        -- window keeps a margin rather than an oval map.
        mapRound.shape = SHAPE_CIRCLE
        local fr = (w < h and w or h) * 0.5
        local cx, cy = x + w * 0.5, y + h * 0.5
        local r = contentRadius(w, h, inset)
        mapRound.cx, mapRound.cy, mapRound.cr = cx, cy, r
        local segs = circleSegs(fr)
        mapRound.n = outlineCircle(mapRound.px, mapRound.py, cx, cy, r, segs)
        mapRound.fn = outlineCircle(framePx, framePy, cx, cy, fr, segs)
        -- A polygon's inradius is r*cos(pi/segs); the largest box inside that is
        -- 1/sqrt(2) of it per axis.
        local shrink = math.cos(PI / segs)
        local a = r * shrink * 0.70710678
        mapRound.fx1, mapRound.fy1, mapRound.fx2, mapRound.fy2 =
            cx - a, cy - a, cx + a, cy + a
        circleBands(cx, cy, r, shrink)
        return
    end

    local r = rounding - pad
    local capW, capH = (x2 - x1) * 0.5, (y2 - y1) * 0.5
    if r > capW then r = capW end
    if r > capH then r = capH end
    if r < 0.5 then r = 0 end
    mapRound.r = r
    mapRound.shape = r > 0 and SHAPE_ROUND or SHAPE_RECT

    local segs = cornerSegs(r)
    mapRound.n = outlineRoundRect(mapRound.px, mapRound.py, x1, y1, x2, y2, r, segs)
    mapRound.fn = outlineRoundRect(framePx, framePy, x, y, x + w, y + h,
        rounding, cornerSegs(rounding))
    roundRectBands(x1, y1, x2, y2, r, math.cos(PI / (4 * segs)))
    -- Only the corner squares can disagree with the scissor; roundClipNeeded
    -- checks the cross directly.
    mapRound.fx1, mapRound.fy1, mapRound.fx2, mapRound.fy2 = x1, y1, x2, y2
end

-- Does a box need cutting rather than scissoring? Rounded rects get the exact
-- cross test (whole rows of tiles pass untouched); a circle its inscribed box
-- (coarser; a mini map draws few tiles).
local function roundClipNeeded(ax, ay, bx, by)
    local m = mapRound
    local s = m.shape
    if s == SHAPE_RECT then return false end
    if s == SHAPE_CIRCLE then
        return not (ax >= m.fx1 and bx <= m.fx2 and ay >= m.fy1 and by <= m.fy2)
    end
    local r = m.r
    if ax >= m.x1 + r and bx <= m.x2 - r then return false end
    if ay >= m.y1 + r and by <= m.y2 - r then return false end
    return true
end

-- Sutherland-Hodgman scratch: two sets of parallel arrays, ping-ponged per
-- outline edge, u/v interpolated along (exact: every quad is affine). Reused:
-- this runs per quad per frame.
local clipX, clipY, clipU, clipV = {}, {}, {}, {}
local swapX, swapY, swapU, swapV = {}, {}, {}, {}

local function setClipQuad(x1, y1, u1, v1, x2, y2, u2, v2, x3, y3, u3, v3, x4, y4, u4, v4)
    clipX[1], clipY[1], clipU[1], clipV[1] = x1, y1, u1, v1
    clipX[2], clipY[2], clipU[2], clipV[2] = x2, y2, u2, v2
    clipX[3], clipY[3], clipU[3], clipV[3] = x3, y3, u3, v3
    clipX[4], clipY[4], clipU[4], clipV[4] = x4, y4, u4, v4
    return 4
end

-- Clip the working polygon to the frame outline (convex against convex: one
-- fan covers the result). -> vertex count in clipX/clipY/clipU/clipV; 0 missed.
local function clipToMapRound(n)
    local m = mapRound
    local mn = m.n
    for e = 1, mn do
        local ex, ey = m.px[e], m.py[e]
        local e2 = e % mn + 1
        local dx, dy = m.px[e2] - ex, m.py[e2] - ey
        -- A rounded rect at exactly half the window puts two arc ends on one
        -- point: skip the zero-length edge.
        if dx == 0 and dy == 0 then goto continue end
        local out = 0
        local jx, jy, ju, jv = clipX[n], clipY[n], clipU[n], clipV[n]
        local jd = dx * (jy - ey) - dy * (jx - ex)
        local jIn = jd >= 0
        for i = 1, n do
            local ix, iy, iu, iv = clipX[i], clipY[i], clipU[i], clipV[i]
            local id = dx * (iy - ey) - dy * (ix - ex)
            local iIn = id >= 0
            if iIn ~= jIn then
                local t = jd / (jd - id)
                out = out + 1
                swapX[out] = jx + (ix - jx) * t
                swapY[out] = jy + (iy - jy) * t
                swapU[out] = ju + (iu - ju) * t
                swapV[out] = jv + (iv - jv) * t
            end
            if iIn then
                out = out + 1
                swapX[out], swapY[out], swapU[out], swapV[out] = ix, iy, iu, iv
            end
            jx, jy, ju, jv, jd, jIn = ix, iy, iu, iv, id, iIn
        end
        clipX, swapX = swapX, clipX
        clipY, swapY = swapY, clipY
        clipU, swapU = swapU, clipU
        clipV, swapV = swapV, clipV
        n = out
        if n < 3 then return 0 end
        ::continue::
    end
    return n
end

-- Scratch vectors (ImDrawList takes ImVec2 by value).
local sp1, sp2, sp3, sp4 = imgui.ImVec2(0, 0), imgui.ImVec2(0, 0), imgui.ImVec2(0, 0), imgui.ImVec2(0, 0)
local su1, su2, su3, su4 = imgui.ImVec2(0, 0), imgui.ImVec2(0, 0), imgui.ImVec2(0, 0), imgui.ImVec2(0, 0)
local fanA, fanB, fanC = imgui.ImVec2(0, 0), imgui.ImVec2(0, 0), imgui.ImVec2(0, 0)
local fanUA, fanUB, fanUC = imgui.ImVec2(0, 0), imgui.ImVec2(0, 0), imgui.ImVec2(0, 0)
-- A quad gains at most one vertex per outline edge: 4 + MAX_OUTLINE. Raw ffi
-- memory, so the emit clamps rather than trusting the arithmetic.
local CLIP_POINTS_MAX = MAX_OUTLINE + 8
local clipPoints = ffi.new('ImVec2[?]', CLIP_POINTS_MAX)

-- Fan the polygon out as degenerate quads (d == c): AddImageQuad is mimgui's
-- only textured primitive, and the zero-area triangle rasterises nothing.
local function emitClippedImage(drawList, texture, n)
    fanA.x, fanA.y = clipX[1], clipY[1]
    fanUA.x, fanUA.y = clipU[1], clipV[1]
    for i = 2, n - 1 do
        fanB.x, fanB.y = clipX[i], clipY[i]
        fanUB.x, fanUB.y = clipU[i], clipV[i]
        fanC.x, fanC.y = clipX[i + 1], clipY[i + 1]
        fanUC.x, fanUC.y = clipU[i + 1], clipV[i + 1]
        drawList:AddImageQuad(texture, fanA, fanB, fanC, fanC,
            fanUA, fanUB, fanUC, fanUC, mapTint)
    end
end

-- Screen-space shoelace: positive is clockwise (y down), the winding
-- AddConvexPolyFilled expects. Fires only for a subject quad wound the other
-- way (a gang zone rotated past a quarter turn).
local function emitClippedFill(drawList, n, col)
    if n > CLIP_POINTS_MAX then n = CLIP_POINTS_MAX end
    local area = 0
    local jx, jy = clipX[n], clipY[n]
    for i = 1, n do
        local ix, iy = clipX[i], clipY[i]
        area = area + (jx * iy - ix * jy)
        jx, jy = ix, iy
    end
    if area < 0 then
        for i = 1, n do
            local p = clipPoints[i - 1]
            p.x, p.y = clipX[n + 1 - i], clipY[n + 1 - i]
        end
    else
        for i = 1, n do
            local p = clipPoints[i - 1]
            p.x, p.y = clipX[i], clipY[i]
        end
    end
    drawList:AddConvexPolyFilled(clipPoints, n, col)
end

-- One map tile, axis-aligned (the fixed-north pass).
local function drawMapTileRect(drawList, texture, x1, y1, x2, y2, u1, v1, u2, v2)
    if roundClipNeeded(x1, y1, x2, y2) then
        local n = clipToMapRound(setClipQuad(
            x1, y1, u1, v1,
            x2, y1, u2, v1,
            x2, y2, u2, v2,
            x1, y2, u1, v2))
        if n >= 3 then emitClippedImage(drawList, texture, n) end
        return
    end
    sp1.x, sp1.y = x1, y1
    sp2.x, sp2.y = x2, y2
    su1.x, su1.y = u1, v1
    su2.x, su2.y = u2, v2
    drawList:AddImage(texture, sp1, sp2, su1, su2, mapTint)
end

-- One map tile, rotated (the MiniMap's rotate-with-camera pass).
local function drawMapTileQuad(drawList, texture, x1, y1, x2, y2, x3, y3, x4, y4,
        u1, v1, u2, v2, u3, v3, u4, v4)
    if roundClipNeeded(math.min(x1, x2, x3, x4), math.min(y1, y2, y3, y4),
                       math.max(x1, x2, x3, x4), math.max(y1, y2, y3, y4)) then
        local n = clipToMapRound(setClipQuad(
            x1, y1, u1, v1, x2, y2, u2, v2, x3, y3, u3, v3, x4, y4, u4, v4))
        if n >= 3 then emitClippedImage(drawList, texture, n) end
        return
    end
    sp1.x, sp1.y = x1, y1
    sp2.x, sp2.y = x2, y2
    sp3.x, sp3.y = x3, y3
    sp4.x, sp4.y = x4, y4
    su1.x, su1.y = u1, v1
    su2.x, su2.y = u2, v2
    su3.x, su3.y = u3, v3
    su4.x, su4.y = u4, v4
    drawList:AddImageQuad(texture, sp1, sp2, sp3, sp4, su1, su2, su3, su4, mapTint)
end

-- One gang zone, axis-aligned.
local function drawMapZoneRect(drawList, x1, y1, x2, y2, col)
    if x1 > x2 then x1, x2 = x2, x1 end
    if y1 > y2 then y1, y2 = y2, y1 end
    if roundClipNeeded(x1, y1, x2, y2) then
        local n = clipToMapRound(setClipQuad(
            x1, y1, 0, 0, x2, y1, 0, 0, x2, y2, 0, 0, x1, y2, 0, 0))
        if n >= 3 then emitClippedFill(drawList, n, col) end
        return
    end
    sp1.x, sp1.y = x1, y1
    sp2.x, sp2.y = x2, y2
    drawList:AddRectFilled(sp1, sp2, col)
end

-- One gang zone, rotated.
local function drawMapZoneQuad(drawList, x1, y1, x2, y2, x3, y3, x4, y4, col)
    if roundClipNeeded(math.min(x1, x2, x3, x4), math.min(y1, y2, y3, y4),
                       math.max(x1, x2, x3, x4), math.max(y1, y2, y3, y4)) then
        local n = clipToMapRound(setClipQuad(
            x1, y1, 0, 0, x2, y2, 0, 0, x3, y3, 0, 0, x4, y4, 0, 0))
        if n >= 3 then emitClippedFill(drawList, n, col) end
        return
    end
    sp1.x, sp1.y = x1, y1
    sp2.x, sp2.y = x2, y2
    sp3.x, sp3.y = x3, y3
    sp4.x, sp4.y = x4, y4
    drawList:AddQuadFilled(sp1, sp2, sp3, sp4, col)
end

-- Pull a marker's centre inside the frame. On a rounded rect the AABB corners
-- lie outside the shape, so the centre walks back onto the curve by the
-- marker's half DIAGONAL (square markers poke through at the corner). On the
-- circle, as the game does, the centre goes on the rim. Unchanged when it fits.
local HALF_DIAGONAL = 1.4143

-- Outside the shape? Only the circle asks (other shapes fill the window).
local function outsideMapRound(cx, cy)
    local m = mapRound
    if m.shape ~= SHAPE_CIRCLE then return false end
    local dx, dy = cx - m.cx, cy - m.cy
    return dx * dx + dy * dy > m.cr * m.cr
end

local function clampToMapRound(cx, cy, half)
    local m = mapRound
    local s = m.shape
    if s == SHAPE_RECT then return cx, cy end
    if s == SHAPE_CIRCLE then
        -- CRadar::LimitRadarPoint: a point past the radar is normalised onto
        -- the unit circle and the blip drawn CENTRED there, half over the rim,
        -- whatever its size. Rotation-invariant about the player, so clamping
        -- in screen space after the rotation equals the game's radar space.
        local lim = m.cr
        local dx, dy = cx - m.cx, cy - m.cy
        local d = math.sqrt(dx * dx + dy * dy)
        if d <= lim or d <= 0 then return cx, cy end
        return m.cx + dx / d * lim, m.cy + dy / d * lim
    end
    local r = m.r
    local ccx, ccy
    if cx < m.x1 + r then ccx = m.x1 + r elseif cx > m.x2 - r then ccx = m.x2 - r else return cx, cy end
    if cy < m.y1 + r then ccy = m.y1 + r elseif cy > m.y2 - r then ccy = m.y2 - r else return cx, cy end
    local dx, dy = cx - ccx, cy - ccy
    local d = math.sqrt(dx * dx + dy * dy)
    local lim = r - half * HALF_DIAGONAL
    if lim < 0 then lim = 0 end
    if d <= lim or d <= 0 then return cx, cy end
    local sc = lim / d
    return ccx + dx * sc, ccy + dy * sc
end

-- The border, stroked from the frame outline after the map layers and before
-- the blips (blips over the border; the stroke's AA edge covers the content's
-- hard one). AddPolyline centres it on the path, as ImGui's border did.
local function drawMapFrame(drawList, name, borderSize)
    local n = mapRound.fn
    if borderSize <= 0 or n < 3 then return end
    if n > MAX_OUTLINE then n = MAX_OUTLINE end
    for i = 1, n do
        local v = frameVerts[i - 1]
        v.x, v.y = framePx[i], framePy[i]
    end
    local col = imgui.GetColorU32_Vec4((name == "MiniMap")
        and FastMap.MiniMapBorderColor or FastMap.BorderColor)
    drawList:AddPolyline(frameVerts, n, col, borderSize, imgui.DrawFlags.Closed)
end

-- `drawHalf`: the half extent actually drawn when wider than the pinned box
-- (icons add padding after pinning); only the corner pull-in uses it.
local function calculateEdgeOfScreen(windowPos, half, screenX, screenY, drawHalf)
    if mapRound.shape == SHAPE_CIRCLE then
        -- The circle: the rim is the edge, so clamping the centre onto it is all.
        local ix, iy = clampToMapRound(screenX + half, screenY + half, 0)
        return ix - half, iy - half
    end
    local pad = currentFrameInset
    local winLeft = windowPos.x + pad
    local winTop = windowPos.y + pad
    local winRight = windowPos.x + imgui.GetWindowWidth() - pad
    local winBottom = windowPos.y + imgui.GetWindowHeight() - pad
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
            -- In a rounded corner the AABB clamp lands outside the frame: walk the
            -- centre back onto the radius.
            ix, iy = clampToMapRound(ix, iy, drawHalf or half)
            screenX = ix - half
            screenY = iy - half
            return screenX, screenY
        end
    end 
    return screenX, screenY
end

-- Returns the scroll it just asked ImGui for, or nil when nothing changed. Draw
-- from that, never imgui.GetScrollX(): SetScrollX only sets a target applied
-- at the next BeginChild, and pairing this frame's zoom with last frame's
-- scroll throws the view thousands of world units for one frame.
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
            if not isDragging[0] then
                isDragging[0] = true
                lastMouseX[0] = mousePos.x
                lastMouseY[0] = mousePos.y
            else
                local deltaX = mousePos.x - lastMouseX[0]
                local deltaY = mousePos.y - lastMouseY[0]
            
                -- The pending scroll when the wheel also moved this frame.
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
        end
    end
    return pendingScrollX, pendingScrollY
end

local centerToMapPosition = function(mapX, mapY, name)
    local winSize = mark.sv(mark.wsCentre, imgui.GetWindowWidth(), imgui.GetWindowHeight())
            
    local scrollX = mapX - (winSize.x / 2)
    local scrollY = mapY - (winSize.y / 2)
            
    local contentWidth = (baseSize[0] * customMapData[name].zoom[0]) * (12 + 2 * mapOuterMarginSizeInTiles)
    local maxScrollX = math.max(0, contentWidth - winSize.x)
    local maxScrollY = math.max(0, contentWidth - winSize.y)
    if scrollX < 0 then scrollX = 0 elseif scrollX > maxScrollX then scrollX = maxScrollX end
    if scrollY < 0 then scrollY = 0 elseif scrollY > maxScrollY then scrollY = maxScrollY end
    imgui.SetScrollX(scrollX)
    imgui.SetScrollY(scrollY)
    -- Handed back for the same reason (SetScrollX lands next BeginChild): the
    -- MiniMap re-centres every frame and would lag one frame behind.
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

-- One cell of the map grid, margins included: its texture and UVs. A cell on
-- the islands draws its detail tile when `level` asks and fastmap.tiles has it
-- (or a lower level) loaded; the rest draw the overview. `priority` orders tile
-- loads, nearest the middle first; nil asks for nothing (corner cover).
local CELL_UV = 1 / 12
local function mapCell(texture, style, level, rx, ry, margin, priority)
    local c, r = rx - margin, ry - margin
    if c < 0 or c >= 12 or r < 0 or r >= 12 then
        local ocean = fastmapOceanOffsets
        return texture, ocean.x, ocean.y, ocean.z, ocean.w
    end
    if level > 0 and priority then
        local tile, uvMin, uvMax = tilesM.get(style, level, c, r, priority)
        if tile then return tile, uvMin, uvMin, uvMax, uvMax end
    end
    return texture, c * CELL_UV, r * CELL_UV, (c + 1) * CELL_UV, (r + 1) * CELL_UV
end

local function fastmapRenderMap(drawList, scrollX, scrollY, windowPos, name)
    -- CRadar::DrawMap draws the map only when mapShouldDrawn: not in an
    -- interior (the area and the player's own area code), not blips-only.
    if name == "MiniMap" and not mapDrawn then
        return
    end

    -- on-demand: the HD map only loads once the toggle actually needs it
    local style = FastMap.UseHD[0] and "mapHD" or "map"
    waitAndLoadTexture(style)

    -- The overview is the base (margins, zoomed out, cells whose tile loads).
    local texture = imguiTextures[style]
    if not texture then
        return
    end
    lastOverview = style

    local mapData = customMapData[name]
    local tSize = baseSize[0] * mapData.zoom[0]
    local M = mapOuterMarginSizeInTiles
    local totalTiles = 12 + 2 * M
    local cp0 = mark.sv(mark.cp0, imgui.GetCursorPosX(), imgui.GetCursorPosY())
    local winSize = mark.sv(mark.ws, imgui.GetWindowWidth(), imgui.GetWindowHeight())
    -- The detail level for tSize-px cells (0 = the overview), and the view's
    -- middle in cells (tile loads are ordered by it).
    local level = tilesM.choose(style, tSize)
    local vx = (scrollX + winSize.x * 0.5 - cp0.x) / tSize
    local vy = (scrollY + winSize.y * 0.5 - cp0.y) / tSize
    if currentMapRotationEnabled then
        if drawList and drawList.AddImageQuad ~= nil then
            local rx_min = math.max(0, math.floor((scrollX - cp0.x) / tSize) - 2)
            local ry_min = math.max(0, math.floor((scrollY - cp0.y) / tSize) - 2)
            local rx_max = math.min(totalTiles - 1, math.floor((scrollX + winSize.x - cp0.x) / tSize) + 2)
            local ry_max = math.min(totalTiles - 1, math.floor((scrollY + winSize.y - cp0.y) / tSize) + 2)
            -- The extra ring covers the corners at any angle; only cells within
            -- half the window's diagonal (plus half a cell) can show, so only
            -- those ask for a tile.
            local reach = 0.5 * math.sqrt(winSize.x * winSize.x + winSize.y * winSize.y) / tSize + 0.7072
            reach = reach * reach

            local pivotMapX, pivotMapY = convertGameToImGuiMapCoords(currentMapRotationCenterX, currentMapRotationCenterY, mapData.zoom[0])
            local px = pivotMapX - scrollX + windowPos.x
            local py = pivotMapY - scrollY + windowPos.y
            local ang = getGameRadarOrientation()
            local cos_a = math.cos(ang)
            local sin_a = math.sin(ang)

            -- Rotation keeps a cell's distance from the pivot: a cell centred
            -- farther than the farthest visible point plus half its diagonal
            -- cannot show, and is skipped rather than clipped away.
            local ex = math.max(math.abs(windowPos.x - px), math.abs(windowPos.x + winSize.x - px))
            local ey = math.max(math.abs(windowPos.y - py), math.abs(windowPos.y + winSize.y - py))
            local far = math.sqrt(ex * ex + ey * ey)
            if mapRound.shape == SHAPE_CIRCLE then
                local d = math.sqrt((mapRound.cx - px) ^ 2 + (mapRound.cy - py) ^ 2) + mapRound.cr
                if d < far then far = d end
            end
            local limit = far / tSize + 0.7072
            limit = limit * limit
            local pcx, pcy = (pivotMapX - cp0.x) / tSize, (pivotMapY - cp0.y) / tSize

            for ry = ry_min, ry_max do
                for rx = rx_min, rx_max do
                    local ox, oy = rx + 0.5 - pcx, ry + 0.5 - pcy
                    if ox * ox + oy * oy > limit then goto nextCell end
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

                    -- rotated about (px, py); inline, a closure here was built every draw
                    local ax, ay = s1x - px, s1y - py
                    local p1x, p1y = px + ax * cos_a - ay * sin_a, py + ax * sin_a + ay * cos_a
                    ax, ay = s2x - px, s2y - py
                    local p2x, p2y = px + ax * cos_a - ay * sin_a, py + ax * sin_a + ay * cos_a
                    ax, ay = s3x - px, s3y - py
                    local p3x, p3y = px + ax * cos_a - ay * sin_a, py + ax * sin_a + ay * cos_a
                    ax, ay = s4x - px, s4y - py
                    local p4x, p4y = px + ax * cos_a - ay * sin_a, py + ax * sin_a + ay * cos_a

                    local dx, dy = rx + 0.5 - vx, ry + 0.5 - vy
                    local priority = dx * dx + dy * dy
                    local tex, u0, v0, u1, v1 = mapCell(texture, style, level, rx, ry, M,
                        priority <= reach and priority or nil)
                    drawMapTileQuad(drawList, tex,
                        p1x, p1y, p2x, p2y, p3x, p3y, p4x, p4y,
                        u0, v0, u1, v0, u1, v1, u0, v1)
                    ::nextCell::
                end
            end
            return
        end
    end
    do
        -- The non-rotated path (FastMap, FixedNorth MiniMap) draws through the
        -- draw list, not imgui.Image widgets: exact float positions (1.92's
        -- item layout snapped them per frame, the jitter) and far less
        -- per-item cost. The Dummy in renderMap keeps the scroll extent.
        local rx_min = math.max(0, math.floor((scrollX - cp0.x) / tSize))
        local ry_min = math.max(0, math.floor((scrollY - cp0.y) / tSize))
        local rx_max = math.min(totalTiles - 1, math.floor((scrollX + winSize.x - cp0.x) / tSize))
        local ry_max = math.min(totalTiles - 1, math.floor((scrollY + winSize.y - cp0.y) / tSize))
        for ry = ry_min, ry_max do
            for rx = rx_min, rx_max do
                local sx0 = (cp0.x + rx * tSize) - scrollX + windowPos.x
                local sy0 = (cp0.y + ry * tSize) - scrollY + windowPos.y
                local dx, dy = rx + 0.5 - vx, ry + 0.5 - vy
                local tex, u0, v0, u1, v1 = mapCell(texture, style, level, rx, ry, M, dx * dx + dy * dy)
                drawMapTileRect(drawList, tex,
                    sx0, sy0, sx0 + tSize, sy0 + tSize, u0, v0, u1, v1)
            end
        end
    end
end


-- /perf rows per renderMap pass ("ui:MiniMap/tiles", nested under the window's
-- row). Off, a flag check. Keys built once per window and pass.
do
    local ok, perf = pcall(require, 'akacross.perf')
    mark.perf = ok and type(perf) == 'table' and perf or nil
end
mark.keys = setmetatable({}, {__index = function(byWindow, name)
    local keys = setmetatable({}, {__index = function(t, pass)
        local key = 'ui:' .. tostring(name) .. '/' .. pass
        t[pass] = key
        return key
    end})
    byWindow[name] = keys
    return keys
end})
function mark.finish(key, t0, m0, ...)
    mark.perf.finish(key, t0, m0, true)
    return ...
end
--- mark.timed(window, pass, fn, ...) -> fn(...), timed while /perf is on.
function mark.timed(name, pass, fn, ...)
    local perf = mark.perf
    if not (perf and perf.on) then return fn(...) end
    local t0, m0 = perf.begin()
    return mark.finish(mark.keys[name][pass], t0, m0, fn(...))
end

-- Copy game bytes into a kept buffer: a gangzone pointer and fPosition
-- reference were a new cdata each listed slot.
do
    local move
    for _, sym in ipairs({"RtlMoveMemory", "memmove"}) do
        pcall(ffi.cdef, string.format(
            'void fm_move_%s(void* dst, uintptr_t src, size_t n) __asm__("%s");', sym, sym))
        -- a missing symbol raises on lookup: try the next
        local ok, fn = pcall(function() return ffi.C["fm_move_" .. sym] end)
        if ok and fn then move = fn; break end
    end
    local buf = ffi.new("uint8_t[24]")  -- stGangzone: 4 floats + 2 uint32
    local pos = ffi.cast("float*", buf)
    local col = ffi.cast("uint32_t*", buf + 16)
    mark.gzBuf, mark.gzPos, mark.gzCol = buf, pos, col
    if move then
        function mark.gzRead(addr)
            move(buf, addr, 24)
            return pos, col
        end
    else
        local tmp = ffi.new("uint8_t*[1]")
        function mark.gzRead(addr)
            tmp[0] = ffi.cast("uint8_t*", addr)
            ffi.copy(buf, tmp[0], 24)
            return pos, col
        end
    end
end

local function fastmapGangzones(drawList, scrollX, scrollY, windowPos, name)
    -- DrawRadarGangOverlay runs inside DrawRadarMap: not in interiors or
    -- blips-only.
    mark.zonesFlash[name] = false
    if name == "MiniMap" and not mapDrawn then
        return
    end
    local mapData = customMapData[name]
    -- The Style tab's opacity times each zone's server alpha.
    local look = styleOf(name)
    local zoneOpacity = look and look.GangZoneOpacity[0] or 1.0
    if zoneOpacity <= 0 then return end
    local gangZoneData = capture().refreshGangZonePool()
    if gangZoneData then
        -- Without fill anti-aliasing: its feathered fringe doubles up where two
        -- zones meet, and at a rotated zone's diagonal, as faint lines. The
        -- game's radar draws them hard-edged too.
        local flags = drawList.Flags
        drawList.Flags = bit.band(flags, bit.bnot(imgui.DrawListFlags.AntiAliasedFill))
        local currentTime = os.clock()
        local flashFactor = (math.sin(currentTime * math.pi * 2) + 1) / 2

        -- The pass runs under the clip rect mapRound.x1..y2: a zone wholly
        -- outside it would draw nothing, so it is skipped before its colour.
        local zoom = mapData.zoom[0]
        local cx1, cy1, cx2, cy2 = mapRound.x1, mapRound.y1, mapRound.x2, mapRound.y2
        local ox, oy = windowPos.x - scrollX, windowPos.y - scrollY
        local gv = mark.gzViews
        if not gv or gv.of ~= gangZoneData then
            local P = "struct stGangzonePool"
            gv = {of = gangZoneData,
                ptrs = ffi.cast("uintptr_t*", gangZoneData),
                listed = ffi.cast(game and "uint8_t*" or "int*", ffi.cast("uint8_t*", gangZoneData) + ffi.offsetof(P, "iIsListed"))}
            mark.gzViews = gv
        end
        local ptrs, listed = gv.ptrs, gv.listed
        for i = 0, 1023 do
            if listed[i] ~= 0 then
                local addr = tonumber(ptrs[i]) or 0
                if addr ~= 0 then
                local pos, cols = mark.gzRead(addr)
                local minX, maxX = math.min(pos[0], pos[2]), math.max(pos[0], pos[2])
                local minY, maxY = math.min(pos[1], pos[3]), math.max(pos[1], pos[3])
                local x1, y1, x2, y2, x3, y3, x4, y4
                local ax, ay, bx, by
                if currentMapRotationEnabled then
                    x1, y1 = convertGameCoordsToImGuiMapCoords(minX, minY, nil, nil, zoom)
                    x2, y2 = convertGameCoordsToImGuiMapCoords(maxX, minY, nil, nil, zoom)
                    x3, y3 = convertGameCoordsToImGuiMapCoords(maxX, maxY, nil, nil, zoom)
                    x4, y4 = convertGameCoordsToImGuiMapCoords(minX, maxY, nil, nil, zoom)
                    x1, y1, x2, y2 = x1 + ox, y1 + oy, x2 + ox, y2 + oy
                    x3, y3, x4, y4 = x3 + ox, y3 + oy, x4 + ox, y4 + oy
                    ax, bx = math.min(x1, x2, x3, x4), math.max(x1, x2, x3, x4)
                    ay, by = math.min(y1, y2, y3, y4), math.max(y1, y2, y3, y4)
                else
                    x1, y1 = convertGameCoordsToImGuiMapCoords(minX, minY, nil, nil, zoom)
                    x2, y2 = convertGameCoordsToImGuiMapCoords(maxX, maxY, nil, nil, zoom)
                    x1, y1, x2, y2 = x1 + ox, y1 + oy, x2 + ox, y2 + oy
                    ax, bx = math.min(x1, x2), math.max(x1, x2)
                    ay, by = math.min(y1, y2), math.max(y1, y2)
                end
                local shown = bx >= cx1 and ax <= cx2 and by >= cy1 and ay <= cy2
                if shown and mapRound.shape == SHAPE_CIRCLE then
                    -- nearest point of the box to the centre, outside the disc
                    local mcx, mcy = mapRound.cx, mapRound.cy
                    local nx = mcx < ax and ax or (mcx > bx and bx or mcx)
                    local ny = mcy < ay and ay or (mcy > by and by or mcy)
                    local dx, dy, r = nx - mcx, ny - mcy, mapRound.cr
                    shown = dx * dx + dy * dy <= r * r
                end
                if shown then
                    -- The flash blend from the packed colours (0xAARRGGBB), no
                    -- tables per zone; the ImVec4 below swaps r and b, as it
                    -- always did.
                    local dw = cols[0]
                    local alt = cols[1]
                    if alt ~= dw then mark.zonesFlash[name] = true end
                    local r0, ra = bit.band(bit.rshift(dw, 16), 0xFF), bit.band(bit.rshift(alt, 16), 0xFF)
                    local g0, ga = bit.band(bit.rshift(dw, 8), 0xFF), bit.band(bit.rshift(alt, 8), 0xFF)
                    local b0, ba = bit.band(dw, 0xFF), bit.band(alt, 0xFF)
                    local col = mark.u32(
                        (b0 + (ba - b0) * flashFactor) / 255,
                        (g0 + (ga - g0) * flashFactor) / 255,
                        (r0 + (ra - r0) * flashFactor) / 255,
                        bit.band(bit.rshift(dw, 24), 0xFF) / 255 * zoneOpacity)
                    if currentMapRotationEnabled then
                        drawMapZoneQuad(drawList, x1, y1, x2, y2, x3, y3, x4, y4, col)
                    else
                        drawMapZoneRect(drawList, x1, y1, x2, y2, col)
                    end
                end
                end
            end
        end
        drawList.Flags = flags
    end
end

-- GTA SA radar-blip flag bytes (tRadarTrace.m_Flags1 / m_Flags2). Byte 1:
-- single-bit flags and a 2-bit coord-appearance field; byte 2: display / type /
-- appearance.
local RADAR_FLAGS1 = {
    BRIGHT = 0x01, TRACKING = 0x02, SHORT_RANGE = 0x04, FRIENDLY = 0x08,
    BLIP_REMAIN = 0x10, BLIP_FADE = 0x20, COORD_APPEARANCE_MASK = 0xC0
}
local RADAR_FLAGS2 = {
    DISPLAY_MASK = 0x03, TYPE_MASK = 0x3C, TYPE_SHIFT = 2,
    APPEARANCE_MASK = 0xC0, APPEARANCE_SHIFT = 6
}

-- CRadar::MAX_RADAR_TRACES. ms_RadarTrace is exactly 175 entries of 0x28 bytes:
-- 0xBA86F0 + 175*0x28 == 0xBAA248, which is where vec2DRadarOrigin starts.
local MAX_RADAR_TRACES = 175

-- A blip's byte-2 fields (icon.m_Flags2) -> display, type, appearance.
-- Runs per trace per pass every frame: no tables.
local function radarBlipFields(flags2)
    local display    = bit.band(flags2, RADAR_FLAGS2.DISPLAY_MASK)
    local blipType   = bit.rshift(bit.band(flags2, RADAR_FLAGS2.TYPE_MASK), RADAR_FLAGS2.TYPE_SHIFT)
    local appearance = bit.rshift(bit.band(flags2, RADAR_FLAGS2.APPEARANCE_MASK), RADAR_FLAGS2.APPEARANCE_SHIFT)
    return display, blipType, appearance
end

-- eBlipDisplay. CRadar::DrawCoordBlip draws only BLIPONLY or BOTH: MARKERONLY is
-- a world marker with no radar blip.
local BLIP_DISPLAY_MARKERONLY, BLIP_DISPLAY_BLIPONLY, BLIP_DISPLAY_BOTH = 1, 2, 3
local function blipShowsOnRadar(display)
    return display == BLIP_DISPLAY_BLIPONLY or display == BLIP_DISPLAY_BOTH
end

-- CHudColours::m_aColours, read live (15 CRGBA entries; indices are
-- eHudColours).
local hudColours = platform.ptr("CRGBA*", 0xBAB22C)
local HUD_RED, HUD_BLUE = 0, 13

local function hudRGBA(index)
    local c = hudColours[index]
    return { r = c.r, g = c.g, b = c.b, a = c.a }
end

-- CRadar::GetRadarTraceColour, called rather than ported: samp.dll replaces
-- it, mapping 0..3999 through its player colour table and 1004..1006 to its
-- vehicle and checkpoint colours. Returns 0xRRGGBBAA.
local nativeTraceColour = ffi.cast("uint32_t (__cdecl*)(uint32_t, bool, bool)", 0x584770)

local function getRadarTraceColour(colour, bright, friendly)
    if MOONDEV then   -- game code is not mapped
        return { r = 255, g = 255, b = 255, a = 255 }
    end
    local c = game and game.getRadarTraceColour(colour, bright, friendly) or nativeTraceColour(colour, bright, friendly)
    return {
        r = bit.band(bit.rshift(c, 24), 0xFF),
        g = bit.band(bit.rshift(c, 16), 0xFF),
        b = bit.band(bit.rshift(c,  8), 0xFF),
        a = bit.band(c, 0xFF),
    }
end

-- Port of tRadarTrace::GetStaticColour: appearance overrides the colour for
-- THREAT/UNK; only FRIEND reads m_nColour. The original hardcodes friendly =
-- false here (THREAT is red whatever m_bFriendly says) - kept.
local function getTraceStaticColour(icon, appearance)
    if appearance == 1 then     -- BLIP_FLAG_THREAT
        return hudRGBA(HUD_BLUE)
    elseif appearance == 2 then -- BLIP_FLAG_UNK
        return hudRGBA(HUD_RED)
    end
    local bright = bit.band(icon.m_Flags1, RADAR_FLAGS1.BRIGHT) ~= 0
    local c = getRadarTraceColour(icon.m_nColour, bright, false)

    -- The colour's alpha counts only with BLIP_FADE (DrawCoordBlip:
    -- `m_bBlipFade ? color.a : CalculateBlipAlpha(realDist)`). SA-MP ships alpha
    -- 0, and distance fade means nothing on a zoomed-out map: opaque.
    if bit.band(icon.m_Flags1, RADAR_FLAGS1.BLIP_FADE) == 0 then
        c.a = 255
    end
    return c
end

-- Forward-declared: fastmapIcons calls renderCheckpoint (defined below) for
-- sprite-0 blips; a nil call would unwind past renderMap's EndChild and
-- PopClipRect and wreck the layout.
local renderCheckpoint

-- CRadar::SetCoordBlip hardcodes m_nBlipSize = 1 (only ChangeBlipScale moves
-- it): every game-created blip is size 1. SA-MP's player markers use 2
-- (off-stream BLIP_COORD) and 3 (streamed BLIP_CHAR).
local GAME_BLIP_SIZE = 1

-- An SA-MP player marker or a real coord blip? Size 1 is always a game blip,
-- but SA-MP uses several sizes (a checkpoint was seen at 3). SA-MP stores the
-- player id in m_nColour, so a value naming a CONNECTED player is a marker;
-- anything else is a packed colour (a checkpoint held 1005, past MAX_PLAYERS).
-- With a slot, the last player scan's verdict stands while the slot still
-- holds that id, so a hidden marker is not asked about every draw.
local function traceIsPlayerMarker(icon, slot)
    if icon.m_nBlipSize == GAME_BLIP_SIZE then return false end
    if slot and mark.plr.marker[slot] == tonumber(icon.m_nColour) then return true end
    return isValidPlayerId(icon.m_nColour)
end

-- eRadarSprite ids with a rule of their own (the enum runs 0..64).
local RADAR_SPRITE_NONE     = 0
local RADAR_SPRITE_MAP_HERE = 3
local RADAR_SPRITE_WAYPOINT = 41
local RADAR_SPRITE_SPRAY    = 63

-- eBlipType, the field m_Flags2 packs at bits 2..5.
local BLIP_CAR, BLIP_CHAR, BLIP_OBJECT = 1, 2, 3
local BLIP_COORD, BLIP_CONTACT_POINT   = 4, 5
local BLIP_PICKUP                      = 7

-- The radar range and the player's vehicle are fastmap.radar's (why the range
-- is recomputed rather than read from 0xBA8314: there, and RADAR_MEMORY.md).
local getPlayerVehicle = radarM.playerVehicle
local MODEL_VORTEX = radarM.MODEL_VORTEX

-- CRadar::DisplayThisBlip's sprite classification as a lookup. DrawBlips walks
-- the traces once per priority (1, 2, 3), so priority is stacking order:
-- locations, then "other", then contact/mission icons. Unlisted is 2 (the
-- switch's `default:`).
local BLIP_PRIORITY_LOCATIONS, BLIP_PRIORITY_OTHER, BLIP_PRIORITY_CONTACTS = 1, 2, 3
local blipSpritePriority = {}
for _, id in ipairs({ 5, 6, 7, 9, 10, 11, 14, 17, 22, 27, 29, 30, 33, 35, 36, 39, 45, 48, 49, 50, 51, 52, 53, 54, 55, 63 }) do
    blipSpritePriority[id] = BLIP_PRIORITY_LOCATIONS
end
for _, id in ipairs({ 8, 12, 13, 15, 16, 18, 21, 23, 24, 25, 26, 28, 34, 37, 38, 40, 42, 43, 44, 46, 47, 58, 59, 60, 61, 62 }) do
    blipSpritePriority[id] = BLIP_PRIORITY_CONTACTS
end
-- NONE/WHITE/CENTRE/MAP_HERE/NORTH are true for every priority in the
-- original: drawn once, in the first pass.
for id = 0, 4 do
    blipSpritePriority[id] = BLIP_PRIORITY_LOCATIONS
end

-- With the player inside (CGame::CanSeeOutSideFromCurrArea() is currArea == 0,
-- and the player's own area code too: radarM.outside) only these sprites show.
local INTERIOR_BLIP_SPRITES = {
    [0] = true, [1] = true, [2] = true, [3] = true, [4] = true,
    [25] = true, -- MAFIACASINO
    [36] = true, -- SCHOOL
    [41] = true, -- WAYPOINT
    [44] = true, -- TRIADSCASINO
    [52] = true, -- CASH
}

-- The pass a sprite draws in, or nil when it must not draw. Not ported: the
-- three pause-menu map-legend toggles the original ANDs in (their offsets are
-- unverified; a wrong byte would blank every icon) - held at their default, on.
local function displayThisBlipPriority(sprite, outside)
    if not outside and not INTERIOR_BLIP_SPRITES[sprite] then
        return nil
    end
    return blipSpritePriority[sprite] or BLIP_PRIORITY_OTHER
end

-- tRadarTrace::GetWorldPos plus DrawEntityBlip's entity resolution. Only
-- SetCoordBlip writes m_vPosition, so a BLIP_CAR/CHAR/OBJECT row carries stale
-- data (seen as 0,0,0); the live position comes from m_nEntityHandle, a CPools
-- ref ((poolIndex << 8) | ref) like MoonLoader's script handles. Not ported:
-- m_pEntryExit positions (SA-MP never creates those).
local function traceWorldPos(icon, blipType)
    if blipType == BLIP_COORD or blipType == BLIP_CONTACT_POINT then
        return icon.m_vPosition.x, icon.m_vPosition.y
    end

    -- tonumber: the field is uint32 cdata, and these go to opcode wrappers.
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
            -- The return shape is read off the call: moonloader_reference.lua's
            -- leading-boolean claim for 01BB is unreliable.
            local a, b, c, d = getObjectCoordinates(handle)
            if d ~= nil then
                return b, c
            end
            return a, b
        end
    end
    -- BLIP_PICKUP indexes CPickups::aPickUps, not a CPools ref; BLIP_SPOTLIGHT
    -- and BLIP_AIRSTRIP need state we do not read. None carry sprites on SA-MP.
    return nil
end

-- Port of CRadar::DrawRadarSprite: the sprite is CENTRED on the blip
-- (`x - w, y - h, x + w, y + h`) and drawn opaque and untinted (unlike height
-- markers). The atlas cell stands in for the game's CSprite2d.
local function renderSpriteBlip(drawList, scrollX, scrollY, windowPos, name, sprite, worldX, worldY)
    if imguiTextures.mapIcons == nil then
        return
    end

    -- The atlas is constant: each sprite's UV rect is worked out once.
    local rects = mark.rects
    local rect = rects[sprite]
    if rect == nil then
        local a, b, c, d = atlasRect(ICONS_ATLAS, sprite)
        rect = a and {a, b, c, d} or false
        rects[sprite] = rect
    end
    if not rect then
        return
    end
    local u0, v0, u1, v1 = rect[1], rect[2], rect[3], rect[4]

    local mapData = customMapData[name]
    local size = mapData.sizes.Icon[0]
    -- Per-icon padding, a setting of its own (not the window's border).
    local borderSize = mapData.borderSizes.Icon[0]
    local half = size / 2

    local iconX, iconY = convertGameCoordsToImGuiMapCoords(worldX, worldY, nil, nil, mapData.zoom[0])
    local screenX = iconX - scrollX + windowPos.x - half
    local screenY = iconY - scrollY + windowPos.y - half
    if mapData.displayIconsOnEdge[0] then
        screenX, screenY = calculateEdgeOfScreen(windowPos, half, screenX, screenY,
            half + borderSize / 2)
    elseif mapRound.shape == SHAPE_CIRCLE and outsideMapRound(screenX + half, screenY + half) then
        -- Pinning off: the scissor cuts off-view icons, except in the circle's
        -- four outside corners.
        return
    end

    local sv = mark.sv
    drawList:AddImage(
        imguiTextures.mapIcons,
        sv(mark.v1, screenX - (borderSize / 2), screenY - (borderSize / 2)),
        sv(mark.v2, screenX + size + (borderSize / 2), screenY + size + (borderSize / 2)),
        sv(mark.v3, u0, v0),
        sv(mark.v4, u1, v1),
        drawTint
    )
end

-- Sprite blips bucketed by DisplayThisBlip priority as flat {sprite, x, y}
-- triples, in one scan (DrawBlips rescans per priority). Refilled in place, so
-- a frame allocates nothing.
local iconBuckets = { {}, {}, {} }
local iconBucketCounts = { 0, 0, 0 }

local function fastmapIcons(drawList, scrollX, scrollY, windowPos, name)
    if radarTrace == nil then
        return
    end

    -- FastMap stands in for FrontEndMenuManager.m_bDrawingMap (the pause map),
    -- MiniMap for the radar: that decides whether a SHORT_RANGE blip (SA-MP's
    -- MAPICON_LOCAL) draws from anywhere or only within radar range.
    local drawingMap = name ~= "MiniMap"
    local outside = radarM.outside()

    -- Once per frame. The range is the radius on screen (radar range x zoom
    -- preset), so a short-range icon appears as it crosses the rim. A script
    -- radar zoom makes DrawCoordBlip use 255 (SA-MP never sets one).
    local originX, originY, radarRange
    if not drawingMap then
        originX, originY = getCharCoordinates(PLAYER_PED)
        radarRange = radarM.scriptZoom() ~= 0 and -1 or miniRange
    end

    iconBucketCounts[1], iconBucketCounts[2], iconBucketCounts[3] = 0, 0, 0

    local waypointFound = false
    local waypointX, waypointY

    local tv = mark.traces()
    local u8, i8, stride = tv.u8, tv.i8, tv.stride

    for i = 0, MAX_RADAR_TRACES - 1 do
        local at = i * stride

        -- TRACKING: the game's "slot is live" bit (DrawBlips skips the rest;
        -- they hold stale data).
        if bit.band(u8[at + tv.flags1], RADAR_FLAGS1.TRACKING) == 0 then
            goto continue
        end

        do
            -- int8 is a Lua number through the view (no cdata key).
            local sprite = i8[at + tv.sprite]
            -- Sprites 2..63 except MAP_HERE: exactly the cells of the 4096x128 /
            -- 64px / pad-2 atlas (TORENO, 64, has none). No sprite: a height
            -- marker (fastmapCoordBlips).
            if sprite < ICONS_ATLAS.first_id or sprite > RADAR_SPRITE_SPRAY or sprite == RADAR_SPRITE_MAP_HERE then
                goto continue
            end

            local display, blipType = radarBlipFields(u8[at + tv.flags2])

            -- DrawCoordBlip draws sprites only for BLIPONLY/BOTH too.
            if not blipShowsOnRadar(display) then
                goto continue
            end

            local worldX, worldY = mark.traceWorldXY(tv, i, blipType)
            if worldX == nil then
                goto continue
            end

            for _, ignoreIcon in ipairs(ignoreMapIcons) do
                if math.abs(worldX - ignoreIcon.x) < 1 and math.abs(worldY - ignoreIcon.y) < 1 then
                    goto continue
                end
            end

            -- The waypoint is deferred: DrawBlips draws RADAR_SPRITE_WAYPOINT in
            -- a loop of its own, on top of every other sprite.
            if sprite == RADAR_SPRITE_WAYPOINT then
                waypointFound = true
                waypointX, waypointY = worldX, worldY
                goto continue
            end

            -- `!m_bShortRange || zoomedDist <= 1.0 || m_bDrawingMap`, zoomedDist
            -- being |world - origin| / range.
            if bit.band(u8[at + tv.flags1], RADAR_FLAGS1.SHORT_RANGE) ~= 0 and not drawingMap then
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

-- The non-sprite half of CRadar::DrawCoordBlip: a BLIP_COORD trace without a
-- sprite is a square/triangle height marker (on SA-MP, a server checkpoint).
-- The game draws all squares before any sprite; here they go on top, so the
-- destination is never under a shop icon. BLIP_CHAR/BLIP_CAR are
-- fastmapPlayers' and fastmapVehicles'; an off-stream player marker (size ~= 1,
-- m_nColour a connected player's id) is skipped here too.
local function fastmapCoordBlips(drawList, scrollX, scrollY, windowPos, name)
    if radarTrace == nil then
        return
    end

    local onRadar = name == "MiniMap"
    local px, py
    if onRadar then px, py = getCharCoordinates(PLAYER_PED) end

    local tv = mark.traces()
    local u8, i8, f, stride = tv.u8, tv.i8, tv.f, tv.stride
    for i = 0, MAX_RADAR_TRACES - 1 do
        local at = i * stride
        if bit.band(u8[at + tv.flags1], RADAR_FLAGS1.TRACKING) ~= 0 and i8[at + tv.sprite] == RADAR_SPRITE_NONE then
            -- The colour / player-marker helpers still want the slot; only a
            -- used coord blip is fetched whole.
            local display, blipType, appearance = radarBlipFields(u8[at + tv.flags2])
            if blipShowsOnRadar(display) and blipType == BLIP_COORD then
                local icon = radarTrace[i]
                if not traceIsPlayerMarker(icon, i) then
                local colour = getTraceStaticColour(icon, appearance)
                -- CRadar::CalculateBlipAlpha without BLIP_FADE: on the radar a
                -- blip fades with distance in radar units, `255 - d/6*255`,
                -- floored at 70 (213 at the rim). The pause map is always 255.
                local pxat = i * (stride / 4) + tv.pos
                local wx, wy, wz = f[pxat], f[pxat + 1], f[pxat + 2]
                if onRadar and bit.band(u8[at + tv.flags1], RADAR_FLAGS1.BLIP_FADE) == 0 then
                    local dx, dy = wx - px, wy - py
                    local d = math.sqrt(dx * dx + dy * dy) / miniRange
                    colour.a = math.max(70, 255 - math.floor(d / 6 * 255))
                end
                renderCheckpoint(drawList, scrollX, scrollY, windowPos, name,
                    wx, wy, wz,
                    0, colour)
                end
            end
        end
    end
end

--[[
    Height-marker geometry. A height marker is a filled box at your level, a
    triangle above or below, drawn padded by HEIGHT_TRI_PAD outside the box:
    (size + 2*pad) wide, (size + pad) tall - yet with less ink than the box.
    So the box is matched to the arrow on AREA:

        side = sqrt(triangle area) = sqrt(0.5 * (size + 2*pad) * (size + pad))

    clamped to shrink only (at small sizes the fixed padding would grow it).
    Defined above the three renderers that close over it.
]]
local HEIGHT_TRI_PAD = 1.5

local function heightBoxSide(size)
    local matched = math.sqrt(0.5 * (size + HEIGHT_TRI_PAD * 2) * (size + HEIGHT_TRI_PAD))
    return matched < size and matched or size
end

--[[
    Every outlined triangle on the map (height arrows, your arrow) draws
    through here, so both mimgui builds match. ImGui 1.72 shortened joins
    sharper than 90 degrees (IM_FIXNORMAL2F clamped the averaged normal), so
    a triangle outline came out about half the width asked; 1.92.8 mitres
    correctly. Callers pass the width they want to SEE; on 1.72 it is doubled.
]]
local LEGACY_JOINS = (function()
    local ok, version = pcall(function()
        local v = imgui.GetVersion()
        return type(v) == 'string' and v or ffi.string(v)
    end)
    local minor = ok and tonumber(tostring(version):match('^1%.(%d+)'))
    return minor ~= nil and minor < 80
end)()
local TRIANGLE_STROKE = LEGACY_JOINS and 2.0 or 1.0

-- A height marker's arrow: up (the target is above you) or down.
function mark.arrow(cx, cy, half, up)
    local sv = mark.sv
    if up then
        return sv(mark.v1, cx, cy - half - HEIGHT_TRI_PAD), sv(mark.v2, cx - half - HEIGHT_TRI_PAD, cy + half),
            sv(mark.v3, cx + half + HEIGHT_TRI_PAD, cy + half)
    end
    return sv(mark.v1, cx, cy + half + HEIGHT_TRI_PAD), sv(mark.v2, cx - half - HEIGHT_TRI_PAD, cy - half),
        sv(mark.v3, cx + half + HEIGHT_TRI_PAD, cy - half)
end

local function outlinedTriangle(drawList, p1, p2, p3, fillCol, lineCol, width)
    drawList:AddTriangleFilled(p1, p2, p3, fillCol)
    if width > 0 then
        drawList:AddTriangle(p1, p2, p3, lineCol, width * TRIANGLE_STROKE)
    end
end

-- A height marker's box, filled then outlined. `width` 0 skips the outline
-- (AddRect draws anything under 1px as 1px).
local function outlinedBox(drawList, bx, by, box, fillCol, lineCol, width, rounding)
    local sv = mark.sv
    drawList:AddRectFilled(sv(mark.v1, bx, by), sv(mark.v2, bx + box, by + box), fillCol, rounding or 0)
    if width > 0 then
        drawList:AddRect(
            sv(mark.v1, bx - (width / 2), by - (width / 2)),
            sv(mark.v2, bx + box + (width / 2), by + box + (width / 2)),
            lineCol, 0.0, width)
    end
end

-- The Style tab's markers for one map. The outline colour takes the marker's
-- own alpha; the width is a factor on each marker type's outline.
local STYLE_BLACK = imgui.ImVec4(0, 0, 0, 1)
local STYLE_VEHICLE = imgui.ImVec4(0x8A / 255, 0xBF / 255, 0xF5 / 255, 0.5)   -- clr_DD at half
local STYLE_YOU = imgui.ImVec4(0xAF / 255, 0xAF / 255, 0xAF / 255, 0.95)       -- clr_GREY

local function outlineColor(name, alpha)
    local look = styleOf(name)
    local c = look and look.Markers.Outline or STYLE_BLACK
    return mark.u32(c.x, c.y, c.z, c.w * alpha)
end

local function outlineWidth(name)
    local look = styleOf(name)
    return look and look.Markers.OutlineWidth[0] or 1.0
end

renderCheckpoint = function(drawList, scrollX, scrollY, windowPos, name, cpX, cpY, cpZ, cpType, cpColor)
    local mapData = customMapData[name]
    local size = mapData.sizes.Checkpoint[0]
    local borderSize = mapData.borderSizes.Checkpoint[0] * outlineWidth(name)

    local checkpointX, checkpointY = convertGameCoordsToImGuiMapCoords(cpX, cpY, nil, nil, mapData.zoom[0])
    -- Centred on the blip position, as CRadar draws every shape
    -- (ShowRadarTrace/ShowRadarTraceWithHeight span `pos - size` to
    -- `pos + size`, DrawRadarSprite too); top-left coordinates below.
    local half = size / 2
    local checkpointScreenX = checkpointX - scrollX + windowPos.x - half
    local checkpointScreenY = checkpointY - scrollY + windowPos.y - half
    checkpointScreenX, checkpointScreenY = calculateEdgeOfScreen(windowPos, half, checkpointScreenX, checkpointScreenY,
        half + borderSize / 2)
    local _, _, playerZ = getCharCoordinates(PLAYER_PED)
    local dz = cpZ - playerZ
    -- CRadar::DrawCoordBlip's GetHeight: more than 2m above is an up triangle
    -- (RADAR_TRACE_LOW), more than 4m below a down one (RADAR_TRACE_HIGH),
    -- between a box - lopsided in the original. Used for every marker.
    local ABOVE_THRESHOLD, BELOW_THRESHOLD = 2.0, -4.0
    local cx, cy = checkpointScreenX + half, checkpointScreenY + half
    local fillCol = mark.u32(cpColor.r / 255, cpColor.g / 255, cpColor.b / 255, cpColor.a / 255)
    if dz <= ABOVE_THRESHOLD and dz >= BELOW_THRESHOLD then --middle
        -- Matched to the arrow's ink (heightBoxSide), centred on (cx, cy) like
        -- the arrows, so the marker does not shift between levels.
        local box = heightBoxSide(size)
        outlinedBox(drawList, cx - box / 2, cy - box / 2, box, fillCol,
            outlineColor(name, cpColor.a / 255), borderSize)
    elseif dz < BELOW_THRESHOLD then -- below the player: down-pointing (RADAR_TRACE_HIGH)
        local lineCol = outlineColor(name, cpColor.a / 255)
        local p1, p2, p3 = mark.arrow(cx, cy, half, false)
        outlinedTriangle(drawList, p1, p2, p3, fillCol, lineCol, borderSize)
    else -- above the player: up-pointing (RADAR_TRACE_LOW)
        local lineCol = outlineColor(name, cpColor.a / 255)
        local p1, p2, p3 = mark.arrow(cx, cy, half, true)
        outlinedTriangle(drawList, p1, p2, p3, fillCol, lineCol, borderSize)
    end
end

-- One empty vehicle; what is the same for every vehicle comes in `v`, worked
-- out once per pass.
local renderVehicle = function(drawList, scrollX, scrollY, windowPos, v, vX, vY, vZ)
    local vehicleX, vehicleY = convertGameCoordsToImGuiMapCoords(vX, vY, nil, nil, v.zoom)
    local half = v.half
    local vehicleScreenX = vehicleX - scrollX + windowPos.x - half
    local vehicleScreenY = vehicleY - scrollY + windowPos.y - half
    vehicleScreenX, vehicleScreenY = calculateEdgeOfScreen(windowPos, half, vehicleScreenX, vehicleScreenY,
        half + v.borderSize / 2)
    if vehicleScreenX == nil or vehicleScreenY == nil then return end
    local dz = vZ - v.playerZ
    local thrDown = 2.0
    local thrUp = 4.0
    local cx = vehicleScreenX + half
    local cy = vehicleScreenY + half
    if dz >= -thrUp and dz <= thrDown then
        -- Matched to the arrow's ink (heightBoxSide), centred like the arrows.
        local box = v.box
        outlinedBox(drawList, cx - box / 2, cy - box / 2, box, v.fillCol, v.lineCol, v.borderSize)
    elseif dz < -thrUp then
        local p1, p2, p3 = mark.arrow(cx, cy, half, false)
        outlinedTriangle(drawList, p1, p2, p3, v.fillCol, v.lineCol, v.borderSize)
    elseif dz > thrDown then
        local p1, p2, p3 = mark.arrow(cx, cy, half, true)
        outlinedTriangle(drawList, p1, p2, p3, v.fillCol, v.lineCol, v.borderSize)
    end
end

local showAllPlayers = false -- default: only show players the server wants on the map

local renderPlayer = function(drawList, scrollX, scrollY, windowPos, name, pX, pY, pZ, color)
    -- Alpha first: the top byte of sampGetPlayerColor is the server's
    -- visibility control (00 for ordinary players on an RP server). Never
    -- forced opaque; hidden players cost nothing below.
    local alpha = showAllPlayers and 0.8 or bit.band(bit.rshift(color, 24), 0xFF) / 255
    if alpha <= 0 then return end
    local mapData = customMapData[name]
    local size = mapData.sizes.Player[0]
    local rounding = mapData.borderSizes.Player[0]
    local borderSize = rounding * outlineWidth(name)
    local playerX, playerY = convertGameCoordsToImGuiMapCoords(pX, pY, nil, nil, mapData.zoom[0])
    local half = size / 2
    local playerScreenX = playerX - scrollX + windowPos.x - half
    local playerScreenY = playerY - scrollY + windowPos.y - half
    playerScreenX, playerScreenY = calculateEdgeOfScreen(windowPos, half, playerScreenX, playerScreenY,
        half + borderSize / 2)
    if playerScreenX == nil or playerScreenY == nil then return end
    local fillCol = mark.u32(bit.band(bit.rshift(color, 16), 0xFF) / 255, bit.band(bit.rshift(color, 8), 0xFF) / 255,
        bit.band(color, 0xFF) / 255, alpha)
    local lineCol = outlineColor(name, alpha)
    do
        local _, _, playerZ = getCharCoordinates(PLAYER_PED)
        local dz = pZ - playerZ
        local thrDown = 2.0
        local thrUp = 4.0
        local cx = playerScreenX + half
        local cy = playerScreenY + half
        if dz >= -thrUp and dz <= thrDown then
            -- Matched to the arrow's ink (heightBoxSide), centred like the arrows.
            local box = heightBoxSide(size)
            -- Rounded by the built-in border, whatever the outline width.
            outlinedBox(drawList, cx - box / 2, cy - box / 2, box, fillCol, lineCol, borderSize, rounding)
        elseif dz > -thrUp then
            local p1, p2, p3 = mark.arrow(cx, cy, half, true)
            outlinedTriangle(drawList, p1, p2, p3, fillCol, lineCol, borderSize)
        elseif dz < thrDown then
            local p1, p2, p3 = mark.arrow(cx, cy, half, false)
            outlinedTriangle(drawList, p1, p2, p3, fillCol, lineCol, borderSize)
        end
    end
end

-- CCheckpoints only. C3dMarkers are world geometry, not radar content, and
-- everything with a marker also has a BLIP_COORD trace (fastmapIcons draws
-- it), so a 3d marker without a blip does not appear. To bring them back: a
-- live marker is m_Atomic ~= nil (plus m_Type ~= 257); m_IsInUse is a
-- one-frame token Render3dMarkers clears before scripts run.
-- The used flag is read through one byte pointer: getCheckpoint(i) made a
-- struct reference (a new cdata) for each of the 32 slots on every draw. Only
-- a used slot is fetched whole.
local function fastmapCheckpoints(drawList, scrollX, scrollY, windowPos, name)
    local bytes = mark.cpBytes
    if not bytes then
        bytes = ffi.cast("uint8_t*", checkpointsBase)
        mark.cpBytes, mark.cpStride = bytes, ffi.sizeof("struct stCheckpoint")
        mark.cpUsedAt = ffi.offsetof("struct stCheckpoint", "m_IsUsed")
    end
    local stride, usedAt = mark.cpStride, mark.cpUsedAt
    for i = 0, 31 do
        if bytes[i * stride + usedAt] ~= 0 then
            local cp = getCheckpoint(i)
            local p = cp.m_Pos
            renderCheckpoint(drawList, scrollX, scrollY, windowPos, name, p.x, p.y, p.z, cp.m_Type, cp.m_Colour)
        end
    end
end

-- Vehicles are SA-MP's own BLIP_CAR traces (samp.dll 0.3DL CVehicle::
-- ProcessMarkers, 0x100B7220): an empty car (no driver, no passenger) within
-- 200 units, 3D, of the local ped (the camera when spectating) gets colour
-- 1004 (drawn in the Style tab's Vehicle colour); an objective car gets 1006
-- at scale 3, whatever its range. Script BLIP_CARs without a sprite draw too,
-- as on the game radar. Read 10 times a second and drawn every frame from that.
local VEHICLE_REFRESH_MS = 100
local SAMP_CAR_EMPTY = 1004
local vehicleStyle = {}   -- per pass: what every vehicle shares

-- Views over CRadar::ms_RadarTrace. radarTrace[i] is a new struct reference
-- in an interpreted loop (the icon/coord/vehicle/player scans call natives).
function mark.traces()
    local tv, tr = mark.traceViews, radarTrace
    if tv and tv.of == tr then return tv end
    local T = "struct tRadarTrace"
    tv = {of = tr, u8 = ffi.cast("uint8_t*", tr), i8 = ffi.cast("int8_t*", tr),
        u16 = ffi.cast("uint16_t*", tr), u32 = ffi.cast("uint32_t*", tr),
        f = ffi.cast("float*", tr),
        stride = ffi.sizeof(T), flags1 = ffi.offsetof(T, "m_Flags1"), flags2 = ffi.offsetof(T, "m_Flags2"),
        sprite = ffi.offsetof(T, "m_nBlipSprite"), handle = ffi.offsetof(T, "m_nEntityHandle") / 4,
        colour = ffi.offsetof(T, "m_nColour") / 4, size = ffi.offsetof(T, "m_nBlipSize") / 2,
        pos = ffi.offsetof(T, "m_vPosition") / 4}
    mark.traceViews = tv
    return tv
end

-- World x, y of slot `i` from the views (no struct reference).
function mark.traceWorldXY(tv, i, blipType)
    if blipType == BLIP_COORD or blipType == BLIP_CONTACT_POINT then
        local at = i * (tv.stride / 4) + tv.pos
        return tv.f[at], tv.f[at + 1]
    end
    local handle = tonumber(tv.u32[i * (tv.stride / 4) + tv.handle])
    if blipType == BLIP_CAR then
        if doesVehicleExist(handle) then return getCarCoordinates(handle) end
    elseif blipType == BLIP_CHAR then
        if doesCharExist(handle) then return getCharCoordinates(handle) end
    elseif blipType == BLIP_OBJECT then
        if doesObjectExist(handle) then
            local a, b, c, d = getObjectCoordinates(handle)
            if d ~= nil then return b, c end
            return a, b
        end
    end
    return nil
end

local function fastmapVehicles(drawList, scrollX, scrollY, windowPos, name)
    if radarTrace == nil then return end
    local snap = mark.veh
    local now = os.clock() * 1000
    if now - snap.at >= VEHICLE_REFRESH_MS then
        snap.at = now
        local n, xs, ys, zs, cs, big = 0, snap.x, snap.y, snap.z, snap.c, snap.big
        -- The fields are read through plain pointers into the trace array:
        -- radarTrace[i] made a struct reference for each of the 175 slots
        -- (the loop calls natives, so it runs interpreted and nothing is sunk):
        -- about 1 KB a draw. Only a coloured car's slot is fetched whole.
        local tv = mark.traces()
        local u8, i8, u16, u32, stride = tv.u8, tv.i8, tv.u16, tv.u32, tv.stride
        for i = 0, MAX_RADAR_TRACES - 1 do
            local at = i * stride
            if bit.band(u8[at + tv.flags1], RADAR_FLAGS1.TRACKING) ~= 0 and i8[at + tv.sprite] == RADAR_SPRITE_NONE then
                local display, blipType, appearance = radarBlipFields(u8[at + tv.flags2])
                local handle = tonumber(u32[at / 4 + tv.handle])
                if blipType == BLIP_CAR and blipShowsOnRadar(display) and doesVehicleExist(handle) then
                    n = n + 1
                    xs[n], ys[n], zs[n] = getCarCoordinates(handle)
                    big[n] = u16[at / 2 + tv.size] > 1
                    if u32[at / 4 + tv.colour] == SAMP_CAR_EMPTY then
                        cs[n] = false
                    else
                        local c = getTraceStaticColour(radarTrace[i], appearance)
                        cs[n] = mark.u32(c.r / 255, c.g / 255, c.b / 255, c.a / 255)
                    end
                end
            end
        end
        snap.n = n
    end
    if snap.n == 0 then return end

    local mapData = customMapData[name]
    local v = vehicleStyle
    local size = mapData.sizes.Vehicle[0]
    local bigSize = mapData.sizes.Player[0]   -- scale 3, a streamed player's
    v.zoom = mapData.zoom[0]
    v.borderSize = mapData.borderSizes.Vehicle[0] * outlineWidth(name)
    local look = styleOf(name)
    local emptyCol = imgui.GetColorU32_Vec4(look and look.Markers.Vehicle or STYLE_VEHICLE)
    v.lineCol = outlineColor(name, 1.0)
    local _, _, playerZ = getCharCoordinates(PLAYER_PED)
    v.playerZ = playerZ
    local xs, ys, zs, cs, big = snap.x, snap.y, snap.z, snap.c, snap.big
    for i = 1, snap.n do
        local s = big[i] and bigSize or size
        v.half, v.box = s / 2, heightBoxSide(s)
        v.fillCol = cs[i] or emptyCol
        renderVehicle(drawList, scrollX, scrollY, windowPos, v, xs[i], ys[i], zs[i])
    end
end

-- Players are listed 10 times a second, for both maps, and only the ones the
-- server shows: the colour's alpha is its visibility control (00 for everyone
-- on most RP servers until it shows someone). A hidden player costs two
-- natives per scan and nothing per draw; a shown one's position is read
-- every draw.
local PLAYER_REFRESH_MS = 100

local function playerShown(color)
    return showAllPlayers or bit.band(bit.rshift(color, 24), 0xFF) > 0
end

local function refreshPlayers(snap)
    local pass = mark.pass + 1
    mark.pass = pass
    local drawn = mark.drawn
    local n, ids, peds, traces, colors = 0, snap.id, snap.ped, snap.trace, snap.color
    -- Streamed players straight off the game's ped list; the id is SA-MP's
    -- own, so its colour needs no connected check.
    for _, handle in pairs(getAllChars()) do
        if handle ~= PLAYER_PED then
            local result, id = sampGetPlayerIdByCharHandle(handle)
            if result then
                local color = sampGetPlayerColor(id)
                if not playerShown(color) then
                    drawn[id] = pass   -- hidden, and so is any trace of it
                elseif not sampIsPlayerPaused(id) then
                    drawn[id] = pass
                    n = n + 1
                    ids[n], peds[n], traces[n], colors[n] = id, handle, false, color
                end
            end
        end
    end

    -- Off-stream players from CRadar::ms_RadarTrace: SA-MP parks a BLIP_COORD
    -- on each, with the player id in m_nColour; m_nBlipSize marks it as
    -- SA-MP's (the game's are size 1).
    if radarTrace ~= nil then
        local markers = snap.marker
        local tv = mark.traces()
        local u8, i8, u32, stride = tv.u8, tv.i8, tv.u32, tv.stride
        for i = 0, MAX_RADAR_TRACES - 1 do
            local at = i * stride
            local marker = false
            if bit.band(u8[at + tv.flags1], RADAR_FLAGS1.TRACKING) ~= 0 and i8[at + tv.sprite] == RADAR_SPRITE_NONE then
                local display, blipType = radarBlipFields(u8[at + tv.flags2])
                local id = tonumber(u32[i * (stride / 4) + tv.colour])
                if blipShowsOnRadar(display) and blipType == BLIP_COORD and drawn[id] ~= pass
                   and traceIsPlayerMarker(radarTrace[i]) then
                    drawn[id] = pass
                    marker = id
                    local color = sampGetPlayerColor(id)
                    if playerShown(color) then
                        n = n + 1
                        ids[n], peds[n], traces[n], colors[n] = id, false, i, color
                    end
                end
            end
            markers[i] = marker
        end
    end
    snap.n = n
end

local function fastmapPlayers(drawList, scrollX, scrollY, windowPos, name)
    local snap = mark.plr
    local now = os.clock() * 1000
    if now - snap.at >= PLAYER_REFRESH_MS then
        snap.at = now
        refreshPlayers(snap)
    end
    local ids, peds, traces, colors = snap.id, snap.ped, snap.trace, snap.color
    -- off-stream markers are read through the trace views: radarTrace[slot]
    -- and its m_vPosition were two struct references per marker per draw
    local tv = radarTrace ~= nil and mark.traces() or nil
    for i = 1, snap.n do
        local handle = peds[i]
        if handle then
            -- streamed out since the scan: no ped to read
            if doesCharExist(handle) then
                local px, py, pz = getCharCoordinates(handle)
                renderPlayer(drawList, scrollX, scrollY, windowPos, name, px, py, pz, colors[i])
            end
        else
            -- still that player's marker: a freed slot is reused
            local slot = traces[i]
            local at = slot * tv.stride
            local word = slot * (tv.stride / 4)
            if bit.band(tv.u8[at + tv.flags1], RADAR_FLAGS1.TRACKING) ~= 0 and tv.u32[word + tv.colour] == ids[i] then
                local pos = word + tv.pos
                local f = tv.f
                renderPlayer(drawList, scrollX, scrollY, windowPos, name, f[pos], f[pos + 1], f[pos + 2], colors[i])
            end
        end
    end
end

-- Static compass anchor points, built once.
local compassPoints = {
    {x = 0.0, y = 999999.0, label = 'N'},
    {x = 999999.0, y = 0.0, label = 'E'},
    {x = -999999.0, y = 0.0, label = 'W'},
    {x = 0.0, y = -999999.0, label = 'S'}
}

-- The compass's original look: the fallback before the entry builds Style, and
-- the defaults newMapStyle writes.
local COMPASS_BOX = imgui.ImVec4(0, 0, 0, 0.6)
local COMPASS_WHITE = imgui.ImVec4(1, 1, 1, 1)

local function styled(vec, opacity)
    return mark.u32(vec.x, vec.y, vec.z, vec.w * opacity)
end

local function fastmapCompass(drawList, scrollX, scrollY, windowPos, name)
    -- The Compass tab's settings for this map.
    local look = styleOf(name)
    local st = look and look.Compass
    if st and not st.Show[0] then return end
    local opacity = st and st.Opacity[0] or 1.0
    if opacity <= 0 then return end

    local mapData = customMapData[name]
    local size = mapData.sizes.Compass[0]
    local borderSize = st and st.BorderWidth[0] or mapData.borderSizes.Compass[0]
    local half = size * 0.8

    -- The box is floored at the glyph it holds (measured on "W", the widest, so
    -- all four match). The label uses the map's own face at a size from the
    -- marker, so neither depends on the menu font.
    local overlayFont = fontData and fontData.mapOverlay and fontData.mapOverlay.ptr

    -- The label's readable floor: COMPASS_LABEL_PX, a design size times the
    -- resolution factor the entry publishes. The Compass tab's letter size
    -- scales the result, floor and all.
    local COMPASS_LABEL_PX = 13.0
    local labelPx = math.max(size * 0.6, COMPASS_LABEL_PX * (mapOverlayFactor or 1.0))
        * (st and st.LetterScale[0] or 1.0)

    local labelW, labelH
    if overlayFont then
        labelW, labelH = mark.textsize.size(overlayFont, labelPx, "W")
    else
        local m = imgui.CalcTextSize("W")   -- first frames, before the atlas exists
        labelW, labelH = m.x, m.y
    end

    local minHalf = math.max(labelW, labelH) / 2 + borderSize + 2
    if half < minHalf then
        half = minHalf
    end

    local boxCol = styled(st and st.Box or COMPASS_BOX, opacity)
    local lineCol = styled(st and st.Border or COMPASS_WHITE, opacity)
    local letterCol = styled(st and st.Letter or COMPASS_WHITE, opacity)
    local roundness = st and st.Rounding[0] or 0.22
    local inset = st and st.Inset[0] or 0
    local northOnly = st and st.NorthOnly[0]

    local compass = compassPoints
    for i = 1, #compass do
        local c = compass[i]
        if not (northOnly and c.label ~= 'N') then
            local mapX, mapY = convertGameCoordsToImGuiMapCoords(c.x, c.y, nil, nil, mapData.zoom[0])
            local x = mapX - scrollX + windowPos.x
            local y = mapY - scrollY + windowPos.y
            -- Pinned `inset` further in; on a round frame the rim takes the centre
            -- and it is pulled in along the radius.
            local pin = half + inset
            local left, top = calculateEdgeOfScreen(windowPos, pin, x - pin, y - pin)
            local cx, cy = left + pin, top + pin
            if inset ~= 0 and mapRound.shape == SHAPE_CIRCLE then
                local dx, dy = cx - mapRound.cx, cy - mapRound.cy
                local d = math.sqrt(dx * dx + dy * dy)
                if d > 0 then cx, cy = cx - dx / d * inset, cy - dy / d * inset end
            end
            left, top = cx - half, cy - half
            local right = left + (half * 2)
            local bottom = top + (half * 2)
            -- At least the border, as it always was, unless the box is square.
            local cr = roundness > 0 and math.max(borderSize, (right - left) * roundness) or 0
            local sv = mark.sv
            drawList:AddRectFilled(sv(mark.v1, left, top), sv(mark.v2, right, bottom), boxCol, cr)
            if borderSize > 0 then
                -- nil, not 0, for rounding_corners: 0 is truthy and means "no corners".
                drawList:AddRect(sv(mark.v1, left, top), sv(mark.v2, right, bottom), lineCol, cr, borderSize)
            end
            if overlayFont then
                local tsX, tsY = mark.textsize.size(overlayFont, labelPx, c.label)
                drawList:AddTextFontPtr(overlayFont, labelPx,
                    sv(mark.v3, left + half - (tsX / 2) + 1, top + half - (tsY / 2)),
                    letterCol, c.label)
            else
                local ts = imgui.CalcTextSize(c.label)
                drawList:AddText(sv(mark.v3, left + half - (ts.x / 2) + 1,
                    top + half - (ts.y / 2)), letterCol, c.label)
            end
        end
    end
end

local function fastmapMainPlayer(drawList, mapX, mapY, scrollX, scrollY, windowPos, name)
    local mapData = customMapData[name]
    local borderSize = mapData.borderSizes.MainPlayer[0]
    local size = mapData.sizes.MainPlayer[0]
    local screenX = mapX - scrollX + windowPos.x
    local screenY = mapY - scrollY + windowPos.y

    -- The arrow's CENTRE; calculateEdgeOfScreen takes a top-left.
    local half = size / 2
    screenX, screenY = calculateEdgeOfScreen(windowPos, half, screenX - half, screenY - half)
    screenX, screenY = screenX + half, screenY + half

    local look = styleOf(name)
    local headingRad = -math.rad(getCharHeading(PLAYER_PED) + 90)
    if currentMapRotationEnabled then
        headingRad = headingRad + getGameRadarOrientation()
    end

    local cos_a = math.cos(headingRad)
    local sin_a = math.sin(headingRad)
    local L = size * 1.0
    local B = size * 1.0
    local W = size * 1.0

    -- rot(x, y) = (x*cos - y*sin, x*sin + y*cos), written out: the closure
    -- (and its two upvalues) was built every draw
    local tipX, tipY = L * cos_a - 0 * sin_a, L * sin_a + 0 * cos_a
    local leftX, leftY = -B * cos_a - -W * sin_a, -B * sin_a + -W * cos_a
    local rightX, rightY = -B * cos_a - W * sin_a, -B * sin_a + W * cos_a

    -- Scratch vecs: AddTriangle copies them. Three new ImVec2 a draw was the
    -- mainPlayer row's allocation (about 114 KB/s at the game's frame rate).
    local sv = mark.sv
    local p1 = sv(mark.v1, screenX + tipX, screenY + tipY)
    local p2 = sv(mark.v2, screenX + leftX, screenY + leftY)
    local p3 = sv(mark.v3, screenX + rightX, screenY + rightY)

    -- Half the border, the outline it was tuned to (see outlinedTriangle).
    outlinedTriangle(drawList, p1, p2, p3,
        imgui.GetColorU32_Vec4(look and look.Markers.You or STYLE_YOU),
        outlineColor(name, 1.0),
        borderSize * 0.5 * outlineWidth(name))
end

-- CHud::DrawRadar's aircraft chrome around the radar: the altimeter (plane,
-- heli, or parachute) and the roll ring (plane only). Offsets are fractions of
-- the game's radar rect, design x 36..138 and y 24..108 from the bottom (the
-- four SPRITE_RADAR_DISC quadrants): 102 x 84, so any MiniMap size works.
local RADAR_DESIGN_W, RADAR_DESIGN_H = 102, 84

-- The Vortex is a plane by type but excluded by model from the ring and the
-- heli altimeter branch (MODEL_VORTEX is defined with the radar-range port).
local WEAPON_PARACHUTE = 46

-- CEntity::m_matrix (CPlaceable + 0x14) is RwMatrix-shaped: right at 0x00,
-- forward at 0x10, up at 0x20, each with a filler word - right.z is float 2,
-- up.z float 10.
-- The z of the car's right, forward and up axes. 64-bit: from points a unit away.
local function vehicleAxesZ(car)
    local _, _, z = getOffsetFromCarInWorldCoords(car, 0, 0, 0)
    local _, _, right = getOffsetFromCarInWorldCoords(car, 1, 0, 0)
    local _, _, forward = getOffsetFromCarInWorldCoords(car, 0, 1, 0)
    local _, _, up = getOffsetFromCarInWorldCoords(car, 0, 0, 1)
    return right - z, forward - z, up - z
end

local function getVehicleRollAngle(car)
    if game then
        local right, _, up = vehicleAxesZ(car)
        return math.atan2(-right, up)
    end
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
    -- DrawRotatingRadarSprite runs counter-clockwise on screen: the rotation from
    -- level is atan2(-right.z, up.z) clockwise - ImGui's positive y-down angle.
    return math.atan2(-m[2], m[10])
end

-- The pitch DrawRadarMap feeds its horizon: atan2(-forward.z, up.z), forward.z
-- being float 6.
local function getVehiclePitchAngle(car)
    if game then
        local _, forward, up = vehicleAxesZ(car)
        return math.atan2(-forward, up)
    end
    local pVeh = getCarPointer(car)
    if pVeh == nil or pVeh == 0 then
        return nil
    end
    local matrix = ffi.cast("uint32_t*", pVeh + 0x14)[0]
    if matrix == 0 then
        return nil
    end
    local m = ffi.cast("float*", matrix)
    return math.atan2(-m[6], m[10])
end

-- Flying a plane other than the Vortex: the game swaps the player arrow for
-- the horizon and draws the roll ring.
local function flyingPlane()
    local car = getPlayerVehicle()
    if car == nil then return nil end
    local model = getCarModel(car)
    if isThisModelAPlane(model) and model ~= MODEL_VORTEX then return car end
    return nil
end

--[[
    The artificial horizon CRadar::DrawRadarMap lays over the map in a plane:
    DrawAreaOnRadar, rotation forced to PI, over the world rect

        x: player -1000 .. +1000     y: player - 2*pitch_deg .. player + 2000

    in {20, 175, 20, 200}: a green field from a horizon line 2*pitch_deg
    world units above the centre (nose down raises it). It ignores the map's
    rotation, is scaled like the map, drawn under every blip and cut to the
    frame; not in interiors or blips-only.
]]
local HORIZON_COLOUR = { 20 / 255, 175 / 255, 20 / 255, 200 / 255 }

local function fastmapHorizon(drawList, windowPos, name, radiusPx)
    if name ~= "MiniMap" or not mapDrawn then return end
    local car = flyingPlane()
    if car == nil then return end
    local pitch = getVehiclePitchAngle(car)
    if pitch == nil then return end

    local w, h = customMapData[name].childSize.x, customMapData[name].childSize.y
    local cx, cy = windowPos.x + w * 0.5, windowPos.y + h * 0.5
    local k = radiusPx / miniRange          -- screen px per world unit
    local top = cy - 2 * math.deg(pitch) * k
    local bottom = cy + 2000 * k
    local half = 1000 * k
    if top >= bottom then return end
    drawMapZoneRect(drawList, cx - half, top, cx + half, bottom,
        mark.u32(HORIZON_COLOUR[1], HORIZON_COLOUR[2],
            HORIZON_COLOUR[3], HORIZON_COLOUR[4]))
end

local function fastmapFlightControls(drawList, windowPos, name)
    -- Radar chrome, never on the pause map; blips-only DrawRadar returns before
    -- it.
    if name ~= "MiniMap" or blipsOnly or MOONDEV or not doesCharExist(PLAYER_PED) then
        return
    end

    local car = getPlayerVehicle()
    local model = car ~= nil and getCarModel(car) or nil

    local isPlane = model ~= nil and isThisModelAPlane(model)
    local isHeli  = model ~= nil and isThisModelAHeli(model)
    -- `vehicle && (IsSubPlane() || IsSubHeli() && model != VORTEX) || parachute`:
    -- precedence leaves a Vortex reporting as a plane with an altimeter.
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
        -- The game parks the altimeter left of the radar (design x 20..30); the
        -- map has no outside, so it goes just inside the left edge, with the
        -- game's proportions: 10 wide, inset 6, 4 short at top and bottom.
        local trackX0 = windowPos.x + w * (6 / RADAR_DESIGN_W)
        local trackX1 = trackX0 + w * (10 / RADAR_DESIGN_W)
        local trackY0 = windowPos.y + h * (4 / RADAR_DESIGN_H)
        local trackY1 = windowPos.y + h - h * (4 / RADAR_DESIGN_H)
        local rounding = (trackX1 - trackX0) / 2
        local outline = math.max(1.0, borderSize / 2)

        -- Scratch vectors and mark.u32 (ImGui copies them): this drew about
        -- 15 ImVec2 and 6 ImVec4 a frame in an aircraft.
        local sv = mark.sv
        drawList:AddRectFilled(
            sv(mark.v1, trackX0, trackY0),
            sv(mark.v2, trackX1, trackY1),
            mark.u32(10 / 255, 10 / 255, 10 / 255, 100 / 255),
            rounding
        )
        drawList:AddRect(
            sv(mark.v1, trackX0, trackY0),
            sv(mark.v2, trackX1, trackY1),
            mark.u32(accent.x, accent.y, accent.z, 0.85),
            rounding,
            outline
        )

        -- The bar spans 0..200m below 200, else 0..950m.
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
            sv(mark.v1, lineCX - lineHalfW, lineY - lineThickness),
            sv(mark.v2, lineCX + lineHalfW, lineY),
            mark.u32(200 / 255, 200 / 255, 200 / 255, 200 / 255),
            lineThickness / 2
        )
    end

    if showRing then
        local roll = getVehicleRollAngle(car)
        if roll == nil then
            return
        end

        -- The game's ring is a sprite 1.53x the radar's width around it; here it
        -- is inscribed and built from primitives (a rotating tick ring).
        local cx = windowPos.x + w / 2
        local cy = windowPos.y + h / 2
        local radius = math.min(w, h) * 0.42
        local tickWidth = math.max(1.0, borderSize / 2)

        local sv = mark.sv
        drawList:AddCircle(
            sv(mark.v1, cx, cy), radius,
            mark.u32(accent.x, accent.y, accent.z, 0.35),
            48,
            tickWidth
        )

        -- Twelve ticks rotated with the aircraft; the top one is long and bright,
        -- under the fixed index when level.
        for tick = 0, 11 do
            local a = roll + tick * (math.pi / 6)
            local ux, uy = math.sin(a), -math.cos(a)
            local isMarker = tick == 0
            local inner = radius * (isMarker and 0.78 or 0.90)
            drawList:AddLine(
                sv(mark.v1, cx + ux * inner, cy + uy * inner),
                sv(mark.v2, cx + ux * radius, cy + uy * radius),
                mark.u32(
                    isMarker and accent.x or 1.0,
                    isMarker and accent.y or 1.0,
                    isMarker and accent.z or 1.0,
                    isMarker and 0.95 or 0.4
                ),
                isMarker and (tickWidth * 2) or tickWidth
            )
        end

        -- The fixed index the marker rolls against.
        local indexHalf = radius * 0.07
        local indexTop = cy - radius - indexHalf * 2
        drawList:AddTriangleFilled(
            sv(mark.v1, cx, cy - radius),
            sv(mark.v2, cx - indexHalf, indexTop),
            sv(mark.v3, cx + indexHalf, indexTop),
            mark.u32(1, 1, 1, 0.9)
        )
    end
end

local function renderMap(name)
    mark.orientCaching, mark.orient = true, nil
    local mapData = customMapData[name]
    imgui.SetCursorPos(mark.origin)   -- (0, 0), never written
    imgui.PushStyleVar(imgui.StyleVar.ItemSpacing, windowSpacing)
    if imgui.BeginChild("MapScrollRegion", mapData.childSize, imgui.ChildFlags.None, imgui.WindowFlags.NoScrollbar + imgui.WindowFlags.NoScrollWithMouse) then
        -- one vector per map, refilled from the number getters
        local childStartPos = mark.childStart[name]
        if not childStartPos then childStartPos = imgui.ImVec2(0, 0); mark.childStart[name] = childStartPos end
        childStartPos.x, childStartPos.y = imgui.GetCursorPosX(), imgui.GetCursorPosY()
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
        local pendingScrollX, pendingScrollY = mark.timed(name, 'zoomDrag', fastmapZoomAndDrag, name)

        local drawList = imgui.GetWindowDrawList()
        local windowPos = imgui.GetWindowPos()
        local borderSize = menu[name].borderSize[0]
        local inset = mapFrameInset(name, borderSize)
        currentFrameInset = inset

        -- The radar's state for this frame; the full map keeps the defaults.
        local blank, radiusPx = false, 0
        mapDrawn, blipsOnly, drawTint = true, false, mark.u32(1, 1, 1, 1)
        local look = styleOf(name)
        if look then
            local b = look.MapBrightness[0]
            mapTint = mark.u32(b, b, b, look.MapOpacity[0])
        else
            mapTint = drawTint
        end
        if name == "MiniMap" then
        -- A flashing radar is blanked on alternate runs of 8 frames; the window
        -- stays.
            blank = radarM.flashOff()
            blipsOnly = radarM.blipsOnly()
            mapDrawn = radarM.mapDrawn()

            -- The radius IS the radar range times the eased zoom preset, so it
            -- breathes with speed and altitude, and the content circle's rim is
            -- where short-range icons appear.
            local w, h = mapData.childSize.x, mapData.childSize.y
            radiusPx = contentRadius(w, h, inset)
            local presets, idx = FastMap.MiniMapZoomPresets, FastMap.MiniMapZoomPreset
            local target = (presets and idx) and presets[idx[0]] or 1.0
            miniRange = radarM.range() * radarM.easeZoom(target, imgui.GetIO().DeltaTime)
            mapData.zoom[0] = radiusPx * 6000 / (miniRange * baseSize[0] * 12)
        end

        local mapX, mapY = convertGameCoordsToImGuiMapCoords(playerX, playerY, playerX, playerY, mapData.zoom[0])

        -- Centring runs after the zoom/drag and overrides it when it fires.
        local centredScrollX, centredScrollY = mark.timed(name, 'center', fastmapCenterOnPlayer, mapX, mapY, name)
        if centredScrollX ~= nil then
            pendingScrollX, pendingScrollY = centredScrollX, centredScrollY
        end

        -- Draw from the scroll just REQUESTED, never imgui.GetScrollX() (see
        -- fastmapZoomAndDrag).
        local scrollX = pendingScrollX or imgui.GetScrollX()
        local scrollY = pendingScrollY or imgui.GetScrollY()

        mark.timed(name, 'waypoint', setWayPointOnMap, scrollX, scrollY, windowPos, name)

        local w, h = mapData.childSize.x, mapData.childSize.y
        mark.timed(name, 'frameShape', buildMapRound, windowPos.x, windowPos.y, w, h, inset,
            mapFrameRounding(name, w, h), mapFrameCircle(name))

        if not blank then
            -- Tiles and turfs are cut as emitted: the scissor is their bounding
            -- box. PushClipRect copies the vecs, so the scratch pair is safe.
            local sv = mark.sv
            drawList:PushClipRect(
                sv(mark.v1, mapRound.x1, mapRound.y1),
                sv(mark.v2, mapRound.x2, mapRound.y2), false)
            mark.timed(name, 'tiles', fastmapRenderMap, drawList, scrollX, scrollY, windowPos, name)
            mark.timed(name, 'gangzones', fastmapGangzones, drawList, scrollX, scrollY, windowPos, name)
            mark.timed(name, 'horizon', fastmapHorizon, drawList, windowPos, name, radiusPx)
            drawList:PopClipRect()

            -- The GPS route: over tiles and gangzones, under every blip. One
            -- polyline held by the scissor alone, in the strips a rounded rect
            -- fully contains (cut on that staircase at a corner). No route:
            -- the bands are not cut at all (each one was an ImVec2 pair).
            if gps().routeVisible() then
                for i = 1, mapRound.bandCount do
                    local b = mapRound.bands[i]
                    if b[3] > b[1] and b[4] > b[2] then
                        drawList:PushClipRect(sv(mark.v1, b[1], b[2]), sv(mark.v2, b[3], b[4]), false)
                        mark.timed(name, 'gpsRoute', gps().renderRouteLayer, drawList, scrollX, scrollY, windowPos, name)
                        drawList:PopClipRect()
                    end
                end
            end

            -- The border reaches half its width outside the window plus its AA
            -- fringe: a clip of its own.
            drawList:PushClipRect(
                sv(mark.v1, windowPos.x - borderSize - 2, windowPos.y - borderSize - 2),
                sv(mark.v2, windowPos.x + w + borderSize + 2, windowPos.y + h + borderSize + 2),
                false)
            -- Blips-only has no radar disc: the frame is the disc here.
            if not blipsOnly then
                mark.timed(name, 'border', drawMapFrame, drawList, name, borderSize)
            end
            drawList:PopClipRect()

            -- On the circle an edge marker is centred on the rim, half outside
            -- the frame (and the window, where they meet): this clip reaches half
            -- a window past the frame.
            local over = borderSize
            if mapRound.shape == SHAPE_CIRCLE then
                over = math.max(borderSize, math.min(w, h) * 0.5)
            end
            drawList:PushClipRect(
                sv(mark.v1, windowPos.x + inset - over, windowPos.y + inset - over),
                sv(mark.v2, windowPos.x + w - inset + over, windowPos.y + h - inset + over),
                false)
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
            --                are navigating to is never buried (the game draws
            --                these FIRST: a deliberate inversion)
            mark.timed(name, 'compass', fastmapCompass, drawList, scrollX, scrollY, windowPos, name)
            mark.timed(name, 'vehicles', fastmapVehicles, drawList, scrollX, scrollY, windowPos, name)
            mark.timed(name, 'icons', fastmapIcons, drawList, scrollX, scrollY, windowPos, name)
            mark.timed(name, 'players', fastmapPlayers, drawList, scrollX, scrollY, windowPos, name)
            -- In a plane the horizon stands in for the player arrow.
            if not (name == "MiniMap" and flyingPlane()) then
                mark.timed(name, 'mainPlayer', fastmapMainPlayer, drawList, mapX, mapY, scrollX, scrollY, windowPos, name)
            end
            mark.timed(name, 'coordBlips', fastmapCoordBlips, drawList, scrollX, scrollY, windowPos, name)
            mark.timed(name, 'checkpoints', fastmapCheckpoints, drawList, scrollX, scrollY, windowPos, name)
            -- Radar chrome last: inside the map it has to be on top (the game's
            -- altimeter sits outside the radar).
            mark.timed(name, 'flightControls', fastmapFlightControls, drawList, windowPos, name)
            drawList:PopClipRect()
        end

        if name == "MiniMap" then
            local s = mark.still
            local heading, orient, zoom = getCharHeading(PLAYER_PED), getGameRadarOrientation(), mapData.zoom[0]
            local now, range = os.clock(), radarM.range()
            -- a zoom the range does not explain: the preset easing, a resize
            s.changed = s.zoom == nil or math.abs(zoom / s.zoom - s.range / range) > 1e-4
            -- pixels a second between the last two draws (M.minimapHz)
            s.speed = s.changed and math.huge
                or mark.shift(s, playerX, playerY, heading, orient, range) / math.max(now - s.at, 0.001)
            s.x, s.y, s.heading, s.orient, s.zoom, s.at = playerX, playerY, heading, orient, zoom, now
            s.range = range
            s.scale = baseSize[0] * 12 * zoom / 6000   -- pixels per world unit
            s.radius = math.max(mapData.childSize.x, mapData.childSize.y) * 0.5
            s.alpha = radarM.alpha()
            currentMapRotationEnabled = false
            currentMapRotationCenterX, currentMapRotationCenterY = nil, nil
        end
        currentFrameInset = 0
        mapRound.shape = SHAPE_RECT

        imgui.SetCursorPos(childStartPos)
        local contentWidth = (baseSize[0] * mapData.zoom[0]) * (12 + 2 * mapOuterMarginSizeInTiles)
        local sz = mark.sz
        sz.x, sz.y = contentWidth, contentWidth
        imgui.Dummy(sz)
    end
    imgui.EndChild()
    imgui.PopStyleVar()
    currentFrameInset = 0
    mapRound.shape = SHAPE_RECT
    mark.orientCaching, mark.orient = false, nil
end

-- How far the picture has shifted since `s` (a MiniMap draw), in pixels: the
-- map sliding under you, its edge as the camera turns it, the arrow's tip.
local STILL_PX, ARROW_PX = 0.5, 12
function mark.shift(s, x, y, heading, orient, range)
    local slide = math.max(math.abs(x - s.x), math.abs(y - s.y)) * s.scale
    -- the radar range breathes with speed: the rim moves as it does
    slide = math.max(slide, math.abs(range - s.range) / s.range * s.radius)
    local turn = math.abs(orient - s.orient)
    turn = math.min(turn, 2 * math.pi - turn) * s.radius
    local arrow = math.abs(heading - s.heading)
    arrow = math.rad(math.min(arrow, 360 - arrow)) * ARROW_PX
    return math.max(slide, turn, arrow)
end

--[[
    minimapHz(full, still) -> how often the MiniMap needs redrawing so that it
    is never more than half a pixel behind: `full` while it is that far off
    already, zooms or flashes; otherwise the rate its last two draws moved at
    (driving, the map slides a fraction of a pixel a frame), at least `still`
    - other blips move at the network's rate.
]]
function M.minimapHz(full, still)
    local s = mark.still
    if s.changed ~= false or mark.zonesFlash.MiniMap or radarM.flashing() then return full end
    if math.abs(radarM.alpha() - s.alpha) > 0.001 then return full end
    if not doesCharExist(PLAYER_PED) then return full end
    local x, y = getCharCoordinates(PLAYER_PED)
    if mark.shift(s, x, y, getCharHeading(PLAYER_PED), getGameRadarOrientation(), radarM.range()) >= STILL_PX then
        return full
    end
    return math.min(full, math.max(still, s.speed / STILL_PX))
end

-- Public surface: the entry's renderFunctions and the icon-size calls.
M.ICONS_ATLAS = ICONS_ATLAS
M.fastmapIconSizesUpdate = fastmapIconSizesUpdate
M.renderMap = renderMap
M.getCheckpoint = getCheckpoint

-- Projection, exported for gps so the route and the blips share one world ->
-- map-content transform. The non-rotating converter and the raw orientation
-- are exported (not convertGameCoordsToImGuiMapCoords, which reads CCamera
-- per point): callers hoist the angle (mapRotation() +
-- getGameRadarOrientation()) and rotate their points themselves.
M.convertGameToImGuiMapCoords = convertGameToImGuiMapCoords
M.getGameRadarOrientation = getGameRadarOrientation

-- The rotation state renderMap set for the window it draws (enabled, the
-- world position rotated about); valid only while renderMap runs.
function M.lastOverview() return lastOverview end

function M.mapRotation()
    return currentMapRotationEnabled, currentMapRotationCenterX, currentMapRotationCenterY
end

return M
