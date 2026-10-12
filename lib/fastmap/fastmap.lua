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
local imgui = require('akacross.mimgui')
-- The game's own radar state: visibility, range, draw mode. A leaf - it
-- requires nothing of ours - so it can be top-required.
local radarM = require('fastmap.radar')
-- The detail tiles drawn over the overview when zoomed in. Also a leaf (it
-- needs only akacross.textures and akacross.log); the entry sets it up and
-- pumps it.
local tilesM = require('fastmap.tiles')

local M = { _VERSION = '0.6.3' }  -- 0.6.3: the rotation read once per draw, vehicles from a 10 Hz snapshot; 0.6.2: /perf rows per renderMap pass; 0.6.1: markers without per-frame allocation, hidden players skipped first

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
-- Inset applied to edge-pinned markers while renderMap is on the stack, so
-- they sit on the inner rounded frame instead of the square AABB corner.
local currentFrameInset = 0

-- The radar's state for the MiniMap frame being drawn, set once at the top
-- of renderMap. The full map stands in for the pause map, where none of this
-- applies, so these hold their full-map values whenever it is drawing.
--   miniRange  world radius of the mini map circle: CRadar::m_radarRange
--              times the eased zoom preset. The short-range test and the
--              blip alpha both measure against it.
--   mapDrawn   CRadar::DrawMap's mapShouldDrawn - outside, not blips-only.
--   blipsOnly  Display > Radar Mode: Blips Only.
--   drawTint   white at the window's style alpha. Colours built with
--              GetColorU32Vec4 pick the alpha up by themselves; textures
--              drawn with a literal white do not, so they take this instead.
--   mapTint    the map image's own: the Style tab's brightness and opacity for
--              this map on top of that alpha. Icons keep drawTint, so dimming
--              the map is what makes them stand out.
local miniRange = radarM.RADAR_MIN_RANGE
local mapDrawn, blipsOnly = true, false
local WHITE_U32 = 0xFFFFFFFF
local drawTint = WHITE_U32
local mapTint = WHITE_U32

-- This map's slice of the entry's Style table (the Compass and Style tabs).
-- nil only before the entry has built it; every reader falls back to the look
-- the maps had before it existed.
local function styleOf(name)
    local st = Style
    return st and st[name]
end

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
        uint32_t    m_EntryExitPoolInd;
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
local COMPASS_REFERENCE_ZOOM = 3.0

-- The MiniMap's zoom is no longer a setting: renderMap derives it every frame
-- from the radar range, which moves with your speed and with the zoom preset.
-- Its markers must not follow it. The game draws a blip sprite at a fixed 8
-- design px whatever the range (CRadar::DrawRadarSprite), so a car speeding up
-- zooms the map out under icons that stay the same size. 1.0 is the zoom the
-- MiniMap always opened at, so marker sizes on an existing install are
-- exactly what they were.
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

--[[
    Scratch vectors for the per-marker draws. ImGui takes ImVec2/ImVec4 BY
    VALUE, so one set serves every marker; a fresh cdata per point and per
    colour was most of the minimap's 3.8 MB/s (/perf, 2026-10-09). Valid only
    until the next call that fills them.
]]
-- One table, not seven locals: this chunk sits at Lua's 200-local limit.
-- Defined above everything that uses it (the projection reads its rotation
-- cache); mark.timed and mark.arrow are added further down.
local mark = {v1 = imgui.ImVec2(0, 0), v2 = imgui.ImVec2(0, 0), v3 = imgui.ImVec2(0, 0), v4 = imgui.ImVec2(0, 0),
              c = imgui.ImVec4(0, 0, 0, 0),
              drawn = {}, pass = 0,   -- fastmapPlayers: SA-MP id -> the pass that drew it
              -- renderMap's rotation, read once per draw (getGameRadarOrientation)
              orientCaching = false, orient = nil,
              -- fastmapVehicles' snapshot of the empty vehicles (VEHICLE_REFRESH_MS)
              veh = {n = 0, x = {}, y = {}, z = {}, at = -math.huge}}
function mark.sv(v, x, y) v.x, v.y = x, y; return v end
function mark.u32(r, g, b, a)
    local c = mark.c
    c.x, c.y, c.z, c.w = r, g, b, a
    return imgui.GetColorU32Vec4(c)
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
    -- Inside renderMap the camera cannot move: read it once per draw, not once
    -- per projected point (every vehicle, every gang zone corner).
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
        -- rotated in place: an ImVec2 per projected point was an allocation
        -- per vehicle and per gang zone corner, every frame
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
-- ImGui clips to rectangles and nothing else, so a window with WindowRounding
-- draws its frame round and its content square: the tiles in each corner spill
-- over the bite the frame takes out of it. Painting the spill over is not a
-- fix - what belongs outside the frame is whatever is behind the window, and a
-- draw list cannot erase - so the quads that reach the edge are cut against the
-- frame's outline and re-emitted as triangle fans instead.
--
-- The border is stroked HERE rather than by ImGui, for the same reason the
-- content is cut here: ImGui has no circular window, and its rounded rect is
-- three chords per corner off a 12-point circle table, which reads as a polygon
-- well before the radius reaches what the slider allows. Owning the stroke
-- means the outline the content is cut against and the outline the border is
-- drawn from are the same curve at whatever smoothness the shape needs, so a
-- circle is just another outline rather than a special case. The window's own
-- WindowBorderSize and WindowRounding are held at 0 (see fastmap.lua).
--
-- Three shapes come out of this: a rectangle (rounding 0), a rounded rect, and
-- the circle inscribed in the window.
-- ---------------------------------------------------------------------------
-- Shapes, and how much of the outline each one is worth.
--
-- A chord of an n-gon of radius r sags r*(1 - cos(pi/n)) short of the curve it
-- stands in for, so the segment count that matters is the one that keeps that
-- sag under a fixed number of pixels - which is ImGui's own rule for the same
-- job (ImDrawList::_CalcCircleAutoSegmentCount). What used to be here were two
-- flat divisors, r/4 for a corner and r/6 for a circle, with a comment claiming
-- both stayed under half a pixel. The corner did. The circle did not: r/6 put a
-- 150 px mini map on 25 segments, a 38 px chord sagging 1.2 px, and it read as a
-- polygon because it was one.
local SHAPE_RECT, SHAPE_ROUND, SHAPE_CIRCLE = 0, 1, 2
local PI = math.pi

-- A sixth of a pixel. Below the width of the anti-aliased edge drawn over it,
-- so the curve stops being the thing that limits how round the circle looks.
local ARC_MAX_ERROR = 0.15
local MAX_CORNER_SEGS = 48
local MAX_CIRCLE_SEGS = 196
-- Both outline buffers take the worse of the two shapes: a full circle, or a
-- rounded rect, whose four arcs carry MAX_CORNER_SEGS + 1 points each because
-- outlineArc includes both of its endpoints.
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

-- A quarter of the same curve, so a rounded corner and a circle of equal radius
-- are cut at the same smoothness. Clamped independently of circleSegs: these
-- two used to share an `elseif`, where a floor above the ceiling would have won.
local function cornerSegs(r)
    local s = math.ceil(circleSegs(r) / 4)
    if s < 3 then s = 3 end
    if s > MAX_CORNER_SEGS then s = MAX_CORNER_SEGS end
    return s
end

-- The frame of the map being drawn right now: the outline its content is cut
-- against, the outline its border is stroked from, and the rectangles a layer
-- we do not draw ourselves can be held inside with the scissor. renderMap
-- fills it in before the layer passes and resets it to SHAPE_RECT after.
--
-- Outlines are wound clockwise in screen space (y down) - the winding
-- AddConvexPolyFilled offsets its anti-aliasing fringe outward for, and the
-- one the cutter's inside test assumes.
local mapRound = {
    shape = SHAPE_RECT,
    x1 = 0, y1 = 0, x2 = 0, y2 = 0,
    r = 0,                              -- corner radius, SHAPE_ROUND
    cx = 0, cy = 0, cr = 0,             -- centre and radius, SHAPE_CIRCLE
    -- Box the cutter can be skipped for: anything inside it is inside the
    -- outline, so it goes straight to the plain scissor.
    fx1 = 0, fy1 = 0, fx2 = 0, fy2 = 0,
    n = 0, px = {}, py = {},            -- content outline
    fn = 0,                             -- frame outline, in frameVerts
    bandCount = 0,
    bands = {},
}
for i = 1, 12 do mapRound.bands[i] = {0, 0, 0, 0} end

-- The frame outline lives in Lua arrays like the content one and is copied
-- into this on the way to AddPolyline, which wants a contiguous ImVec2*.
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

-- Corner radius for the named map, clamped to half the window: past that the
-- shape stops being a rounded rect and the slider stops meaning anything.
-- Reads FastMap at call time (entry-owned global).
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

-- The border straddles the window edge, half in and half out, so map content
-- starts half a border thickness inside it.
local function mapFrameInset(_, borderSize)
    return borderSize * 0.5
end

-- Strips of the circle, for the layers held by the scissor alone. Each takes
-- its width from whichever of its own edges is further from the middle, so it
-- is a subset of the shape and can never carry anything outside it.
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

-- Strips of a rounded rect: the first spans the straight sides, the rest step
-- down each corner. One step per 12 px of radius leaves a default corner (12
-- to 16 px) on the single cheap strip it has always had, and only pays for
-- more where the corner is big enough to see the staircase.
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

-- Radius of the content circle for a w x h window: the circle frame's own
-- (what tiles are cut to and edge markers pin to) and, on any other shape, the
-- circle inscribed in it. The mini map's radius-to-range scale is measured
-- against this, so on a round frame the rim is exactly radar range away.
local function contentRadius(w, h, inset)
    local bleed = inset < 0.5 and inset or 0.5
    local r = (w < h and w or h) * 0.5 - (inset - bleed)
    if r < 1 then r = 1 end
    return r
end

-- Build the frame for a window at (x, y) sized w by h, with `inset` of border
-- eating into it. Two concentric outlines come out of this: the content one,
-- inset, that tiles and turfs are cut against, and the frame one, on the
-- window edge, that the border is stroked from.
local function buildMapRound(x, y, w, h, inset, rounding, circle)
    -- Overlap the border by half a pixel. Without it the content's hard edge
    -- and the stroke's anti-aliased inner edge leave a hairline of window
    -- background between them. Never more than the inset, so a borderless map
    -- does not grow past its own outline.
    local bleed = inset < 0.5 and inset or 0.5
    local pad = inset - bleed
    local x1, y1, x2, y2 = x + pad, y + pad, x + w - pad, y + h - pad

    mapRound.x1, mapRound.y1, mapRound.x2, mapRound.y2 = x1, y1, x2, y2
    mapRound.bandCount = 0
    mapRound.n, mapRound.fn = 0, 0

    if circle then
        -- A true circle, inscribed: the radius comes off the SHORT side, so a
        -- window that is not square keeps a margin down its long one rather
        -- than stretching the map into an oval. The mini map is square by
        -- default, where the circle fills it exactly.
        mapRound.shape = SHAPE_CIRCLE
        local fr = (w < h and w or h) * 0.5
        local cx, cy = x + w * 0.5, y + h * 0.5
        local r = contentRadius(w, h, inset)
        mapRound.cx, mapRound.cy, mapRound.cr = cx, cy, r
        local segs = circleSegs(fr)
        mapRound.n = outlineCircle(mapRound.px, mapRound.py, cx, cy, r, segs)
        mapRound.fn = outlineCircle(framePx, framePy, cx, cy, fr, segs)
        -- A polygon's inradius is its circumradius times cos(pi/segs); the
        -- largest box inside THAT is 1/sqrt(2) of it on each axis.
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
    -- Only the corner squares can disagree with the plain scissor; the cross
    -- they leave behind is checked directly in roundClipNeeded.
    mapRound.fx1, mapRound.fy1, mapRound.fx2, mapRound.fy2 = x1, y1, x2, y2
end

-- True when a box needs cutting rather than just scissoring. Rounded rects get
-- the cross test, which is exact and lets whole rows and columns of tiles
-- through untouched; a circle gets its inscribed box, which is coarser but
-- there is no cheap exact answer and a mini map only ever draws a few tiles.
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

-- Sutherland-Hodgman scratch: two sets of parallel arrays, ping-ponged one
-- outline edge at a time. u/v ride along so a vertex created by a cut gets the
-- texture coordinate that belongs to it (every quad here is affine, so linear
-- interpolation is exact). Module-owned and reused - this runs per quad per
-- frame and must not allocate.
local clipX, clipY, clipU, clipV = {}, {}, {}, {}
local swapX, swapY, swapU, swapV = {}, {}, {}, {}

local function setClipQuad(x1, y1, u1, v1, x2, y2, u2, v2, x3, y3, u3, v3, x4, y4, u4, v4)
    clipX[1], clipY[1], clipU[1], clipV[1] = x1, y1, u1, v1
    clipX[2], clipY[2], clipU[2], clipV[2] = x2, y2, u2, v2
    clipX[3], clipY[3], clipU[3], clipV[3] = x3, y3, u3, v3
    clipX[4], clipY[4], clipU[4], clipV[4] = x4, y4, u4, v4
    return 4
end

-- Clip the working polygon to the frame outline. Convex against convex, so the
-- result is convex too and one triangle fan covers it. Returns the new vertex
-- count, still in clipX/clipY/clipU/clipV; 0 means the quad missed the frame.
local function clipToMapRound(n)
    local m = mapRound
    local mn = m.n
    for e = 1, mn do
        local ex, ey = m.px[e], m.py[e]
        local e2 = e % mn + 1
        local dx, dy = m.px[e2] - ex, m.py[e2] - ey
        -- A rounded rect at exactly half the window puts two arc ends on the
        -- same point. Skipping the zero-length edge is the whole fix: its
        -- half-plane test would call every vertex inside anyway.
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

-- Scratch vectors. Every ImDrawList entry point mimgui exposes takes ImVec2 by
-- value, so one set can be rewritten per quad instead of allocating eight of
-- them per tile per frame.
local sp1, sp2, sp3, sp4 = imgui.ImVec2(0, 0), imgui.ImVec2(0, 0), imgui.ImVec2(0, 0), imgui.ImVec2(0, 0)
local su1, su2, su3, su4 = imgui.ImVec2(0, 0), imgui.ImVec2(0, 0), imgui.ImVec2(0, 0), imgui.ImVec2(0, 0)
local fanA, fanB, fanC = imgui.ImVec2(0, 0), imgui.ImVec2(0, 0), imgui.ImVec2(0, 0)
local fanUA, fanUB, fanUC = imgui.ImVec2(0, 0), imgui.ImVec2(0, 0), imgui.ImVec2(0, 0)
-- A quad cannot gain more than one vertex per outline edge, so the ceiling is
-- 4 + MAX_OUTLINE. This is raw ffi memory with no bounds check behind it, so
-- the emit below clamps rather than trusting that arithmetic to stay true.
local CLIP_POINTS_MAX = MAX_OUTLINE + 8
local clipPoints = ffi.new('ImVec2[?]', CLIP_POINTS_MAX)

-- Fan the working polygon out as degenerate quads (d == c): AddImageQuad is
-- the only textured primitive mimgui exposes, and the second triangle of each
-- quad comes out with zero area and rasterises nothing.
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

-- Screen-space shoelace: positive is clockwise with y pointing down, which is
-- the winding AddConvexPolyFilled offsets its fringe outward for. Clipping
-- preserves winding, so this only ever fires for a subject quad handed to us
-- the other way round (a rotated gang zone past a quarter turn).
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
    drawList:AddTriangleFilled(sp1, sp2, sp3, col)
    drawList:AddTriangleFilled(sp1, sp3, sp4, col)
end

-- Pull a marker's centre inside the frame. On a rounded rect, edge pinning
-- clamps to the content AABB, whose corners are outside the shape, so this
-- walks the centre back onto the curve; the limit there is the marker's half
-- DIAGONAL, not its half width, since markers are square and the corner is
-- what would poke through the bite. The circle is the round radar and follows
-- the game instead: centre on the rim. Returns the centre unchanged when it
-- already fits.
local HALF_DIAGONAL = 1.4143

-- Is this point outside the shape? Only the circle asks - every other shape
-- fills its window, so the scissor already answers it.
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
        -- the unit circle, and the blip is drawn CENTRED there - half of it
        -- over the rim. Every edge marker sits on the same circle, whatever
        -- its size. This used to take each marker's half diagonal off the
        -- radius first, which parked every size on a different ring inside
        -- the rim and made a marker near the edge stop short of it instead of
        -- sliding onto it. The circle is rotation-invariant about its centre,
        -- which is also the rotation pivot (the player), so clamping here in
        -- screen space, after the map's rotation, is the same as the game
        -- clamping in radar space before it.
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

-- The border. Stroked from the frame outline after the map layers and before
-- the blips, which keeps the order ImGui gave us - blips over the border -
-- while letting the stroke's anti-aliased inner edge cover the content's hard
-- one. AddPolyline centres the stroke on the path, same as ImGui's own window
-- border did, so the frame sits exactly where it always sat.
local function drawMapFrame(drawList, name, borderSize)
    local n = mapRound.fn
    if borderSize <= 0 or n < 3 then return end
    if n > MAX_OUTLINE then n = MAX_OUTLINE end
    for i = 1, n do
        local v = frameVerts[i - 1]
        v.x, v.y = framePx[i], framePy[i]
    end
    local col = imgui.GetColorU32Vec4((name == "MiniMap")
        and FastMap.MiniMapBorderColor or FastMap.BorderColor)
    drawList:AddPolyline(frameVerts, n, col, true, borderSize)
end

-- `drawHalf` is the half extent of what actually gets DRAWN, when that is
-- wider than the marker box being pinned (map icons add their padding after
-- pinning). It only feeds the rounded-corner pull-in: the straight-edge clamps
-- keep using `half`, so a marker still rides the frame exactly as it did.
local function calculateEdgeOfScreen(windowPos, half, screenX, screenY, drawHalf)
    if mapRound.shape == SHAPE_CIRCLE then
        -- No straight sides to ray-cast against, and no AABB worth pinning to:
        -- the rim IS the edge, so clamping the centre onto it is the whole
        -- operation. Size plays no part (see clampToMapRound).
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
            -- The clamps above pin to the content AABB. In a rounded corner
            -- that lands outside the frame, so walk the centre back onto the
            -- radius before it becomes a marker floating in the bite.
            ix, iy = clampToMapRound(ix, iy, drawHalf or half)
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

-- One cell of the map grid, margins included: the texture to draw it with and
-- its UVs. A cell on the islands draws its detail tile when `level` asks for
-- one and fastmap.tiles has it (or a lower level) loaded; the rest draw the
-- overview. `priority` orders the tile loads, nearest the middle first; nil
-- asks for nothing (a cell the rotated pass draws only to cover the corners).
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
    -- CRadar::DrawMap draws the map section only when mapShouldDrawn: not in
    -- an interior (checked on both the area and the player's own area code),
    -- and not in blips-only mode.
    if name == "MiniMap" and not mapDrawn then
        return
    end

    -- on-demand: the HD map only loads once the toggle actually needs it
    local style = FastMap.UseHD[0] and "mapHD" or "map"
    waitAndLoadTexture(style)

    -- The overview. Detail tiles draw over the cells they cover, but it is
    -- the base: margins, zoomed out, and every cell while its tile loads.
    local texture = imguiTextures[style]
    if not texture then
        return
    end

    local mapData = customMapData[name]
    local tSize = baseSize[0] * mapData.zoom[0]
    local M = mapOuterMarginSizeInTiles
    local totalTiles = 12 + 2 * M
    local cp0 = imgui.GetCursorPos()
    local winSize = imgui.GetWindowSize()
    -- The detail level for cells tSize px wide (0 = the overview), and the
    -- middle of the view in cells, which tile loads are ordered by.
    local level = tilesM.choose(style, tSize)
    local vx = (scrollX + winSize.x * 0.5 - cp0.x) / tSize
    local vy = (scrollY + winSize.y * 0.5 - cp0.y) / tSize
    if currentMapRotationEnabled then
        if drawList and drawList.AddImageQuad ~= nil then
            local rx_min = math.max(0, math.floor((scrollX - cp0.x) / tSize) - 2)
            local ry_min = math.max(0, math.floor((scrollY - cp0.y) / tSize) - 2)
            local rx_max = math.min(totalTiles - 1, math.floor((scrollX + winSize.x - cp0.x) / tSize) + 2)
            local ry_max = math.min(totalTiles - 1, math.floor((scrollY + winSize.y - cp0.y) / tSize) + 2)
            -- The extra ring of cells covers the window's corners at any
            -- angle, but most of it lies outside the window at any given one:
            -- only a cell within half the window's diagonal (plus half its
            -- own) of the middle can show, so only those ask for a tile.
            local reach = 0.5 * math.sqrt(winSize.x * winSize.x + winSize.y * winSize.y) / tSize + 0.7072
            reach = reach * reach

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

                    local dx, dy = rx + 0.5 - vx, ry + 0.5 - vy
                    local priority = dx * dx + dy * dy
                    local tex, u0, v0, u1, v1 = mapCell(texture, style, level, rx, ry, M,
                        priority <= reach and priority or nil)
                    drawMapTileQuad(drawList, tex,
                        p1x, p1y, p2x, p2y, p3x, p3y, p4x, p4y,
                        u0, v0, u1, v0, u1, v1, u0, v1)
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


--[[
    /perf rows per renderMap pass (akacross.perf): "ui:MiniMap/tiles" and the
    like, nested under the window's own ui:MiniMap row, so one in-game
    /perf report says which pass the minimap's time goes to. Off, a pass costs
    one flag check. Keys are built once per window and pass.
]]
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

local function fastmapGangzones(drawList, scrollX, scrollY, windowPos, name)
    -- DrawRadarGangOverlay is called from inside DrawRadarMap, so the turfs go
    -- wherever the map section goes: not in interiors, not in blips-only.
    if name == "MiniMap" and not mapDrawn then
        return
    end
    local mapData = customMapData[name]
    -- The Style tab's opacity for this map, times the alpha the server gave
    -- each zone: the map shows through a dimmed turf instead of under it.
    local look = styleOf(name)
    local zoneOpacity = look and look.GangZoneOpacity[0] or 1.0
    if zoneOpacity <= 0 then return end
    local gangZoneData = capture().refreshGangZonePool()
    if gangZoneData then
        local currentTime = os.clock()
        local flashFactor = (math.sin(currentTime * math.pi * 2) + 1) / 2

        for i = 0, 1023 do
            if gangZoneData.iIsListed[i] ~= 0 and gangZoneData.pGangzone[i] ~= nil then
                local zone = gangZoneData.pGangzone[i]
                local pos = zone.fPosition
                -- The flash blend, straight from the packed colours: two
                -- colour tables and an ImVec4 per zone per frame were most of
                -- this pass's allocation. Channels as convertColor read them
                -- (0xAARRGGBB); the ImVec4 below swaps r and b, as it always did.
                local dw = zone.dwColor
                local alt = zone.dwAltColor or dw
                local r0, ra = bit.band(bit.rshift(dw, 16), 0xFF), bit.band(bit.rshift(alt, 16), 0xFF)
                local g0, ga = bit.band(bit.rshift(dw, 8), 0xFF), bit.band(bit.rshift(alt, 8), 0xFF)
                local b0, ba = bit.band(dw, 0xFF), bit.band(alt, 0xFF)
                local col = mark.u32(
                    (b0 + (ba - b0) * flashFactor) / 255,
                    (g0 + (ga - g0) * flashFactor) / 255,
                    (r0 + (ra - r0) * flashFactor) / 255,
                    bit.band(bit.rshift(dw, 24), 0xFF) / 255 * zoneOpacity)

                local minX, maxX = math.min(pos[0], pos[2]), math.max(pos[0], pos[2])
                local minY, maxY = math.min(pos[1], pos[3]), math.max(pos[1], pos[3])
                if currentMapRotationEnabled then
                    local x1, y1 = convertGameCoordsToImGuiMapCoords(minX, minY, nil, nil, mapData.zoom[0])
                    local x2, y2 = convertGameCoordsToImGuiMapCoords(maxX, minY, nil, nil, mapData.zoom[0])
                    local x3, y3 = convertGameCoordsToImGuiMapCoords(maxX, maxY, nil, nil, mapData.zoom[0])
                    local x4, y4 = convertGameCoordsToImGuiMapCoords(minX, maxY, nil, nil, mapData.zoom[0])

                    drawMapZoneQuad(drawList,
                        x1 - scrollX + windowPos.x, y1 - scrollY + windowPos.y,
                        x2 - scrollX + windowPos.x, y2 - scrollY + windowPos.y,
                        x3 - scrollX + windowPos.x, y3 - scrollY + windowPos.y,
                        x4 - scrollX + windowPos.x, y4 - scrollY + windowPos.y,
                        col)
                else
                    local x1, y1 = convertGameCoordsToImGuiMapCoords(minX, minY, nil, nil, mapData.zoom[0])
                    local x2, y2 = convertGameCoordsToImGuiMapCoords(maxX, maxY, nil, nil, mapData.zoom[0])

                    local screenX1 = x1 - scrollX + windowPos.x
                    local screenY1 = y1 - scrollY + windowPos.y
                    local screenX2 = x2 - scrollX + windowPos.x
                    local screenY2 = y2 - scrollY + windowPos.y

                    drawMapZoneRect(drawList, screenX1, screenY1, screenX2, screenY2, col)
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

-- The radar range (CRadar::m_radarRange) and the player's vehicle live in
-- fastmap.radar now, next to the rest of the game state the mini map follows.
-- Why the range is recomputed rather than read from 0xBA8314 is written up
-- there and in RADAR_MEMORY.md.
local getPlayerVehicle = radarM.playerVehicle
local MODEL_VORTEX = radarM.MODEL_VORTEX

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
-- (CGame::CanSeeOutSideFromCurrArea() is `currArea == 0`, and the player's own
-- area code must be 0 too - radarM.outside checks both) the switch collapses
-- to this whitelist and every other sprite is hidden outright.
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
        screenX, screenY = calculateEdgeOfScreen(windowPos, half, screenX, screenY,
            half + borderSize / 2)
    elseif mapRound.shape == SHAPE_CIRCLE and outsideMapRound(screenX + half, screenY + half) then
        -- With pinning off, an off-view icon is normally cut by the scissor.
        -- A circle leaves four corners of window inside that scissor and
        -- outside the frame, so this is the one shape that has to say no.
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
    local outside = radarM.outside()

    -- Once per frame, not once per trace. The range is the radius actually on
    -- screen (renderMap set it: radar range x zoom preset), so a short-range
    -- icon appears exactly as it crosses the rim.
    --
    -- While a script radar zoom is set, DrawCoordBlip swaps the distance for
    -- 255, so every short-range sprite is out of range; SA-MP never sets it.
    local originX, originY, radarRange
    if not drawingMap then
        originX, originY = getCharCoordinates(PLAYER_PED)
        radarRange = radarM.scriptZoom() ~= 0 and -1 or miniRange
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
            -- comparison against 1.0 is just distance against range.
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

    local onRadar = name == "MiniMap"
    local px, py
    if onRadar then px, py = getCharCoordinates(PLAYER_PED) end

    for i = 0, MAX_RADAR_TRACES - 1 do
        local icon = radarTrace[i]
        if bit.band(icon.m_Flags1, RADAR_FLAGS1.TRACKING) ~= 0 and icon.m_nBlipSprite == RADAR_SPRITE_NONE then
            local _, _, display, blipType, appearance = calculateRadarFlags(icon.m_Flags1, icon.m_Flags2)
            if blipShowsOnRadar(display) and blipType == BLIP_COORD and not traceIsPlayerMarker(icon) then
                local colour = getTraceStaticColour(icon, appearance)
                -- CRadar::CalculateBlipAlpha, the other half of the BLIP_FADE
                -- choice: on the radar a blip without the flag fades with its
                -- distance in radar units, `255 - d/6*255`, floored at 70. It
                -- is still 213 on the rim, so this is a hint, not a fade-out.
                -- The pause map (m_bDrawingMap) always answers 255.
                if onRadar and bit.band(icon.m_Flags1, RADAR_FLAGS1.BLIP_FADE) == 0 then
                    local dx, dy = icon.m_vPosition.x - px, icon.m_vPosition.y - py
                    local d = math.sqrt(dx * dx + dy * dy) / miniRange
                    colour.a = math.max(70, 255 - math.floor(d / 6 * 255))
                end
                renderCheckpoint(drawList, scrollX, scrollY, windowPos, name,
                    icon.m_vPosition.x, icon.m_vPosition.y, icon.m_vPosition.z,
                    0, colour)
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

--[[
    Every outlined triangle on the map - the height arrows of checkpoints,
    vehicles and players, and your own arrow - draws through here, so both
    mimgui builds draw them the same.

    ImGui 1.72 (mimgui 1.7.1) shortened the join at every corner sharper than
    90 degrees: IM_FIXNORMAL2F clamped the squared length of the averaged
    normal to at least 0.5, which pulls the mitre in, so a closed triangle's
    outline came out at (1 - cos corner) of the width it was given - about half
    for these near-equilateral arrows. They were tuned by eye on that: the
    height arrows asked for twice their border, your arrow for its border as
    is. ImGui 1.92.8 mitres correctly (the clamp only bites under about 11
    degrees), so it drew exactly what was asked for and every arrow came out
    twice as heavy as it had looked.

    Callers pass the width they want to SEE. On 1.72 it is doubled again, which
    is exactly what each of them passed before, so nothing there changes.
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

-- A height marker's box, filled then outlined. `width` 0 is no outline at all:
-- AddRect draws anything under 1px as 1px, so it has to be skipped, not thin.
local function outlinedBox(drawList, bx, by, box, fillCol, lineCol, width, rounding)
    local sv = mark.sv
    drawList:AddRectFilled(sv(mark.v1, bx, by), sv(mark.v2, bx + box, by + box), fillCol, rounding or 0)
    if width > 0 then
        drawList:AddRect(
            sv(mark.v1, bx - (width / 2), by - (width / 2)),
            sv(mark.v2, bx + box + (width / 2), by + box + (width / 2)),
            lineCol, 0.0, 0, width)
    end
end

-- The Style tab's markers for one map. The outline colour is taken at `alpha`,
-- the marker's own, so a player the server half-hides keeps a half-hidden
-- outline; the width is a factor on each marker type's built-in outline.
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
    checkpointScreenX, checkpointScreenY = calculateEdgeOfScreen(windowPos, half, checkpointScreenX, checkpointScreenY,
        half + borderSize / 2)
    local _, _, playerZ = getCharCoordinates(PLAYER_PED)
    local dz = cpZ - playerZ
    -- CRadar::DrawCoordBlip's GetHeight: above the player by more than 2m is an
    -- up-pointing triangle (RADAR_TRACE_LOW), below by more than 4m is a
    -- down-pointing one (RADAR_TRACE_HIGH), anything between is a box. The
    -- window is deliberately lopsided in the original. Applied to markers and
    -- checkpoints too so every shape on the map reads the same way.
    local ABOVE_THRESHOLD, BELOW_THRESHOLD = 2.0, -4.0
    local cx, cy = checkpointScreenX + half, checkpointScreenY + half
    local fillCol = mark.u32(cpColor.r / 255, cpColor.g / 255, cpColor.b / 255, cpColor.a / 255)
    if dz <= ABOVE_THRESHOLD and dz >= BELOW_THRESHOLD then --middle
        -- Matched to the arrow's ink rather than drawn at `size` (heightBoxSide),
        -- and centred on (cx, cy) - the same point the arrow branches use - so
        -- the marker does not shift as the target crosses a level.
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

-- One empty vehicle. Everything that is the same for every vehicle (sizes,
-- colours, your height, the zoom) comes in `v`, worked out once per pass.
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
        -- Matched to the arrow's ink rather than drawn at `size` (heightBoxSide),
        -- centred on the same point the arrow branches use.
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
    -- Alpha FIRST. It is the server's visibility control, the top byte of
    -- sampGetPlayerColor (0xAARRGGBB): on an RP server it is 00 for ordinary
    -- players and raised only for the ones the server wants on the map - most
    -- wanted, hunted, turf participants. Never force it opaque: that takes
    -- visibility away from the server. Most players are hidden, so nothing
    -- below (projection, edge clamp, colour) is spent on them.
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
            -- Matched to the arrow's ink rather than drawn at `size` - see
            -- heightBoxSide. Centred on (cx, cy), the same point the arrow
            -- branches use, so the marker does not shift as a player moves
            -- between levels.
            local box = heightBoxSide(size)
            -- rounded by the built-in border, as it always was, however wide
            -- the Style tab makes the outline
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

--[[
    Empty vehicles. Three game calls per streamed vehicle (driver, exists,
    position) every frame were half the minimap's time on Horizon, where the
    streamed area is full of parked cars (/perf ui:MiniMap/vehicles 0.45 ms of
    0.92, 2026-10-09). The list and positions are read 10 times a second and
    drawn every frame from that; a parked car does not move, and one somebody
    takes is gone within VEHICLE_REFRESH_MS.
]]
local VEHICLE_REFRESH_MS = 100
local vehicleStyle = {}   -- per pass: what every vehicle shares

local function fastmapVehicles(drawList, scrollX, scrollY, windowPos, name)
    local snap = mark.veh
    local now = os.clock() * 1000
    if now - snap.at >= VEHICLE_REFRESH_MS then
        snap.at = now
        local n, xs, ys, zs = 0, snap.x, snap.y, snap.z
        for _, vehicle in ipairs(getAllVehicles()) do
            if getDriverOfCar(vehicle) == -1 and doesVehicleExist(vehicle) then
                n = n + 1
                xs[n], ys[n], zs[n] = getCarCoordinates(vehicle)
            end
        end
        snap.n = n
    end
    if snap.n == 0 then return end

    local mapData = customMapData[name]
    local v = vehicleStyle
    local size = mapData.sizes.Vehicle[0]
    v.zoom, v.half, v.box = mapData.zoom[0], size / 2, heightBoxSide(size)
    v.borderSize = mapData.borderSizes.Vehicle[0] * outlineWidth(name)
    local look = styleOf(name)
    v.fillCol = imgui.GetColorU32Vec4(look and look.Markers.Vehicle or STYLE_VEHICLE)
    v.lineCol = outlineColor(name, 1.0)
    local _, _, playerZ = getCharCoordinates(PLAYER_PED)
    v.playerZ = playerZ
    local xs, ys, zs = snap.x, snap.y, snap.z
    for i = 1, snap.n do
        renderVehicle(drawList, scrollX, scrollY, windowPos, v, xs[i], ys[i], zs[i])
    end
end

local function fastmapPlayers(drawList, scrollX, scrollY, windowPos, name)
    -- which SA-MP ids this pass drew: a stamp, not a fresh table per frame
    local pass = mark.pass + 1
    mark.pass = pass
    local drawn = mark.drawn
    -- Streamed players straight off the game's ped list. This used to go
    -- through getVisiblePlayers, which built a table, a position table and a
    -- nickname string per player and sorted them, every frame - for a draw
    -- that needs the id, the position and the colour.
    for _, handle in pairs(getAllChars()) do
        if handle ~= PLAYER_PED then
            local result, id = sampGetPlayerIdByCharHandle(handle)
            if result and not sampIsPlayerPaused(id) then
                drawn[id] = pass
                local color = safeGetPlayerColor(id)
                if showAllPlayers or bit.band(bit.rshift(color, 24), 0xFF) > 0 then
                    local px, py, pz = getCharCoordinates(handle)
                    renderPlayer(drawList, scrollX, scrollY, windowPos, name, px, py, pz, color)
                end
            end
        end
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
            -- tonumber: m_nColour is uint32 cdata and `drawn` is keyed by
            -- plain ids. A cdata key is the cdata object, so the raw field
            -- matched nothing - not the streamed players above it, and not even
            -- another trace for the same id.
            local id = tonumber(icon.m_nColour)
            if blipShowsOnRadar(display) and blipType == BLIP_COORD
               and traceIsPlayerMarker(icon) and drawn[id] ~= pass then
                drawn[id] = pass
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

-- The compass as it looked before it had settings: the fallback while the
-- entry has not built Style, and the defaults newMapStyle writes.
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
    -- with the display and with nothing else. The Compass tab's letter size
    -- scales the result, floor and all.
    local COMPASS_LABEL_PX = 13.0
    local labelPx = math.max(size * 0.6, COMPASS_LABEL_PX * (mapOverlayFactor or 1.0))
        * (st and st.LetterScale[0] or 1.0)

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
            -- Pinned `inset` further in than its own size needs. A round frame
            -- has no sides to keep a distance from - the rim takes the centre
            -- whatever the size - so there it is pulled in along the radius.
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
                drawList:AddRect(sv(mark.v1, left, top), sv(mark.v2, right, bottom), lineCol, cr, nil, borderSize)
            end
            if overlayFont then
                local ts = overlayFont:CalcTextSizeA(labelPx, 9999.0, 0.0, c.label)
                drawList:AddTextFontPtr(overlayFont, labelPx,
                    sv(mark.v3, left + half - (ts.x / 2) + 1, top + half - (ts.y / 2)),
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

    -- screenX/Y is the arrow's CENTRE; calculateEdgeOfScreen takes a marker's
    -- top-left, so go there and back. Passing the centre straight in pinned
    -- the arrow half its size off the edge (and off the rim).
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

    -- Half the border: this arrow asked 1.72 for its whole border and got
    -- 0.4-0.55 of it back (its tip is 53 degrees, its back corners 63), which
    -- is the outline it was tuned to. See outlinedTriangle.
    outlinedTriangle(drawList, p1, p2, p3,
        imgui.GetColorU32Vec4(look and look.Markers.You or STYLE_YOU),
        outlineColor(name, 1.0),
        borderSize * 0.5 * outlineWidth(name))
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

-- The pitch DrawRadarMap feeds its horizon: atan2(-forward.z, up.z), off the
-- same RwMatrix-shaped CMatrix - forward at 0x10, so forward.z is float 6.
local function getVehiclePitchAngle(car)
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

-- True while the player flies a plane other than the Vortex: the case where
-- the game swaps the player arrow for the horizon and draws the roll ring.
local function flyingPlane()
    local car = getPlayerVehicle()
    if car == nil then return nil end
    local model = getCarModel(car)
    if isThisModelAPlane(model) and model ~= MODEL_VORTEX then return car end
    return nil
end

--[[
    The artificial horizon CRadar::DrawRadarMap lays over the map in a plane:
    DrawAreaOnRadar with the rotation forced to PI, over the world rect

        x: player -1000 .. +1000     y: player - 2*pitch_deg .. player + 2000

    in {20, 175, 20, 200}. Rotating by PI flips it, so on screen it is a green
    field filling the radar from a horizon line down: the line sits
    2*pitch_deg world units above the centre, nose down raises it (more
    ground), nose up lowers it. It ignores the map's own rotation, and it is
    world-sized, so it is scaled by the same range as everything else.

    Drawn with the map layers, under every blip, and cut to the frame like the
    turfs are. It belongs to DrawRadarMap, so not in interiors or blips-only.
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
        imgui.GetColorU32Vec4(imgui.ImVec4(HORIZON_COLOUR[1], HORIZON_COLOUR[2],
            HORIZON_COLOUR[3], HORIZON_COLOUR[4])))
end

local function fastmapFlightControls(drawList, windowPos, name)
    -- Radar chrome, not map content: the game draws it around the radar and
    -- never on the pause map. In blips-only mode DrawRadar returns right after
    -- DrawBlips, before either piece.
    if name ~= "MiniMap" or blipsOnly or MOONDEV or not doesCharExist(PLAYER_PED) then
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
    mark.orientCaching, mark.orient = true, nil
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
        local pendingScrollX, pendingScrollY = mark.timed(name, 'zoomDrag', fastmapZoomAndDrag, name)

        local drawList = imgui.GetWindowDrawList()
        local windowPos = imgui.GetWindowPos()
        local borderSize = menu[name].borderSize[0]
        local inset = mapFrameInset(name, borderSize)
        currentFrameInset = inset

        -- The radar's state for this frame. The full map keeps the defaults:
        -- it is the pause map, which none of this reaches.
        local blank, radiusPx = false, 0
        mapDrawn, blipsOnly, drawTint = true, false, imgui.GetColorU32Vec4(imgui.ImVec4(1, 1, 1, 1))
        local look = styleOf(name)
        if look then
            local b = look.MapBrightness[0]
            mapTint = imgui.GetColorU32Vec4(imgui.ImVec4(b, b, b, look.MapOpacity[0]))
        else
            mapTint = drawTint
        end
        if name == "MiniMap" then
            -- A flashing radar is blanked on alternate runs of 8 frames. Only
            -- the drawing goes; the window stays, so nothing opens or closes
            -- 4 times a second.
            blank = radarM.flashOff()
            blipsOnly = radarM.blipsOnly()
            mapDrawn = radarM.mapDrawn()

            -- The zoom is not a setting any more: the mini map's radius IS the
            -- radar range, times the eased zoom preset. So it breathes with
            -- your speed and a plane's altitude exactly as the radar does, and
            -- the circle's rim is where short-range icons appear. The radius
            -- is the content circle's - the inscribed one on a square frame -
            -- which is the rim edge icons are pinned to.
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

        -- The scroll everything below draws from. It has to be the scroll that
        -- was just REQUESTED, never imgui.GetScrollX(): SetScrollX sets a
        -- target that ImGui applies at the next BeginChild, so GetScrollX still
        -- returns the outgoing value for the rest of this frame. Drawing the
        -- new zoom against the outgoing scroll is what threw the map into the
        -- ocean (zoom out) or over San Fierro (zoom in) for one frame per wheel
        -- step - see the note above fastmapZoomAndDrag.
        local scrollX = pendingScrollX or imgui.GetScrollX()
        local scrollY = pendingScrollY or imgui.GetScrollY()

        mark.timed(name, 'waypoint', setWayPointOnMap, scrollX, scrollY, windowPos, name)

        local w, h = mapData.childSize.x, mapData.childSize.y
        mark.timed(name, 'frameShape', buildMapRound, windowPos.x, windowPos.y, w, h, inset,
            mapFrameRounding(name, w, h), mapFrameCircle(name))

        if not blank then
            -- Tiles and turfs are cut to the frame outline as they are emitted, so
            -- the scissor here only has to be their bounding box.
            drawList:PushClipRect(
                imgui.ImVec2(mapRound.x1, mapRound.y1),
                imgui.ImVec2(mapRound.x2, mapRound.y2), false)
            mark.timed(name, 'tiles', fastmapRenderMap, drawList, scrollX, scrollY, windowPos, name)
            mark.timed(name, 'gangzones', fastmapGangzones, drawList, scrollX, scrollY, windowPos, name)
            mark.timed(name, 'horizon', fastmapHorizon, drawList, windowPos, name, radiusPx)
            drawList:PopClipRect()

            -- The GPS route goes over the tiles and the gangzones and under every
            -- blip: a shop icon you are navigating to must never end up beneath the
            -- line pointing at it. gps builds it as one polyline of its own, so the
            -- scissor is the only hold on it, and it gets the strips a rounded rect
            -- fully contains. A route crossing a corner is cut on that staircase
            -- rather than on the arc; it never escapes the frame.
            for i = 1, mapRound.bandCount do
                local b = mapRound.bands[i]
                if b[3] > b[1] and b[4] > b[2] then
                    drawList:PushClipRect(imgui.ImVec2(b[1], b[2]), imgui.ImVec2(b[3], b[4]), false)
                    mark.timed(name, 'gpsRoute', gps().renderRouteLayer, drawList, scrollX, scrollY, windowPos, name)
                    drawList:PopClipRect()
                end
            end

            -- The border reaches half its thickness outside the window, and its
            -- anti-aliased edge a pixel past that, so it gets a clip of its own
            -- rather than the overlay's - which stops exactly where the stroke
            -- does and would shave the fringe off.
            drawList:PushClipRect(
                imgui.ImVec2(windowPos.x - borderSize - 2, windowPos.y - borderSize - 2),
                imgui.ImVec2(windowPos.x + w + borderSize + 2, windowPos.y + h + borderSize + 2),
                false)
            -- Blips-only has no radar disc: the frame is the disc here.
            if not blipsOnly then
                mark.timed(name, 'border', drawMapFrame, drawList, name, borderSize)
            end
            drawList:PopClipRect()

            -- On the circle an edge marker is centred ON the rim, as the game
            -- draws it, so half of it lies outside the frame - and at the four
            -- points where the rim meets the window edge, outside the window.
            -- Everything this clip holds is either inside the circle or pinned
            -- to it, so it can safely reach half a window past the frame.
            local over = borderSize
            if mapRound.shape == SHAPE_CIRCLE then
                over = math.max(borderSize, math.min(w, h) * 0.5)
            end
            drawList:PushClipRect(
                imgui.ImVec2(windowPos.x + inset - over, windowPos.y + inset - over),
                imgui.ImVec2(windowPos.x + w - inset + over, windowPos.y + h - inset + over),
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
            --                are navigating to is never buried. The game draws
            --                these FIRST (DrawBlips runs isSprite = false before
            --                isSprite = true); this is a deliberate inversion.
            mark.timed(name, 'compass', fastmapCompass, drawList, scrollX, scrollY, windowPos, name)
            mark.timed(name, 'vehicles', fastmapVehicles, drawList, scrollX, scrollY, windowPos, name)
            mark.timed(name, 'icons', fastmapIcons, drawList, scrollX, scrollY, windowPos, name)
            mark.timed(name, 'players', fastmapPlayers, drawList, scrollX, scrollY, windowPos, name)
            -- In a plane the game draws no player arrow on the radar; the
            -- horizon under the map stands in for it (DrawBlips skips it).
            if not (name == "MiniMap" and flyingPlane()) then
                mark.timed(name, 'mainPlayer', fastmapMainPlayer, drawList, mapX, mapY, scrollX, scrollY, windowPos, name)
            end
            mark.timed(name, 'coordBlips', fastmapCoordBlips, drawList, scrollX, scrollY, windowPos, name)
            mark.timed(name, 'checkpoints', fastmapCheckpoints, drawList, scrollX, scrollY, windowPos, name)
            -- Radar chrome last. The game draws it under the blips instead, but it
            -- can afford to: its altimeter sits outside the radar where nothing
            -- overlaps. Ours is inside the map, so it has to be on top to stay
            -- readable.
            mark.timed(name, 'flightControls', fastmapFlightControls, drawList, windowPos, name)
            drawList:PopClipRect()
        end

        if name == "MiniMap" then
            currentMapRotationEnabled = false
            currentMapRotationCenterX, currentMapRotationCenterY = nil, nil
        end
        currentFrameInset = 0
        mapRound.shape = SHAPE_RECT

        imgui.SetCursorPos(childStartPos)
        local contentWidth = (baseSize[0] * mapData.zoom[0]) * (12 + 2 * mapOuterMarginSizeInTiles)
        imgui.Dummy(imgui.ImVec2(contentWidth, contentWidth))
    end
    imgui.EndChild()
    imgui.PopStyleVar()
    currentFrameInset = 0
    mapRound.shape = SHAPE_RECT
    mark.orientCaching, mark.orient = false, nil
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
