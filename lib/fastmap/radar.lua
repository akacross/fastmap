--[[
    fastmap.radar - the game's own radar state, read so the mini map shows,
    hides and scales exactly when GTA:SA's radar would.

    Everything here is a port of a condition in gta-reversed (CHud::Draw,
    CHud::DrawRadar, CRadar::DrawMap), and every address comes from its
    StaticRef declarations or a struct offset counted from its headers. The
    full table - condition, source line, address, how each offset was
    anchored - is docs/RADAR_PARITY.md in the fastmap repo. Keep the two in
    step.

    Four jobs:
      hiddenReason / flashOff / alpha / blipsOnly / mapDrawn
                        whether and how the radar is drawn this frame
      range             CRadar::m_radarRange, recomputed from live state
      hideGameRadar     keeping the game's own radar off while ours is up
      easeZoom          the smoothed zoom-preset multiplier

    moondev maps the game's address range zero-filled, so every flag reads 0
    there: visible, "map and blips", not faded, not flashing.
]]

local ffi = require('ffi')
local bit = require('bit')

local M = { _VERSION = '0.1.0' }

-- ---------------------------------------------------------------------------
-- Addresses (docs/RADAR_PARITY.md)
-- ---------------------------------------------------------------------------
-- FrontEndMenuManager is 0xBA6748 (MenuManager.cpp:21). Offsets counted from
-- MenuManager.h: m_bHudOn +0x21 and m_nRadarMode +0x24 are the two bytes
-- SA-MP's radar toggle writes, which pins the count.
local pMenuActive       = ffi.cast('uint8_t*', 0xBA67A4)  -- m_bMenuActive, +0x5C
local pActivateMenuNext = ffi.cast('uint8_t*', 0xBA677B)  -- m_bActivateMenuNextFrame, +0x33
local pRadarMode        = ffi.cast('int32_t*', 0xBA676C)  -- m_nRadarMode, +0x24

-- TheCamera is 0xB6F028 (Camera.cpp:10). m_bWideScreenOn is the 38th of the
-- bools that open CCamera after CPlaceable (0x18); m_fFadeAlpha is the float
-- after the header's own field_BF8.
local pWideScreen       = ffi.cast('uint8_t*', 0xB6F065)  -- +0x3D
local pFadeAlpha        = ffi.cast('float*',   0xB6FC24)  -- +0xBFC

local pScriptNoRadar    = ffi.cast('uint8_t*', 0xBAA3FB)  -- CHud::bScriptDontDisplayRadar
local pItemToFlash      = ffi.cast('int16_t*', 0xBAB1DC)  -- CHud::m_ItemToFlash (eHudItem : int16)
local pDrawingVital     = ffi.cast('uint8_t*', 0xBAB1DE)  -- CHud::bDrawingVitalStats
local pExitEnterState   = ffi.cast('int32_t*', 0x96A7CC)  -- CEntryExitManager::ms_exitEnterState
local pReplayMode       = ffi.cast('int8_t*',  0xA43088)  -- CReplay::Mode (eReplayMode : int8)
local pTakePhoto        = ffi.cast('uint8_t*', 0xC8A7C1)  -- CWeapon::ms_bTakePhoto
local pCineyCamFrame    = ffi.cast('uint32_t*', 0xB6EC40) -- gbCineyCamProcessedOnFrame
local pFrameCounter     = ffi.cast('uint32_t*', 0xB7CB4C) -- CTimer::m_FrameCounter
local pRadarZoomValue   = ffi.cast('uint8_t*', 0xA444A3)  -- CTheScripts::RadarZoomValue

local RADAR_MODE_BLIPS_ONLY, RADAR_MODE_OFF = 1, 2
local ITEM_RADAR = 8
local MODE_PLAYBACK = 1

-- ---------------------------------------------------------------------------
-- Hiding the game's radar
-- ---------------------------------------------------------------------------
--[[
    Not displayRadar. Opcode 0581 writes CHud::bScriptDontDisplayRadar, which
    is the flag hiddenReason has to READ: SA-MP hides the radar through it (its
    toggle writes 0xBAA3FB and m_bHudOn together), and so does any script.
    Owning it meant a server hiding the radar never reached the mini map, and
    handing the radar back on unload could un-hide it underneath SA-MP.

    So CHud::DrawRadar (0x58A330, Hud.cpp:47) gets a `ret` for as long as the
    mini map stands in for it. CHud::Draw still runs every branch, which is what
    keeps bDrawingVitalStats live. samp.dll does not hook DrawRadar; it swaps
    the CALL in CHud::Draw for a wrapper that saves and restores its widescreen
    radar scale around `mov edx, 0x58A330; call edx`, and that is harmless when
    the callee returns at once.

    The saved byte is written back only while the patch is still ours - still
    `ret` - so a hook installed over it in the meantime is never torn in half.
    If the patch cannot be made, displayRadar is the fallback, and then the
    script flag is ours again and hiddenReason must not read it.
]]
local DRAW_RADAR = 0x58A330
local RET = 0xC3

local hideState     -- nil | 'patch' | 'flag' | 'foreign'
local savedByte
local memoryM

local function mem()
    if memoryM == nil then
        local ok, m = pcall(require, 'memory')
        memoryM = ok and m or false
    end
    return memoryM or nil
end

--- The logger for the one-off notes below; the entry hands its own in.
local log = { warn = function() end, info = function() end }
function M.setLog(l) if l then log = l end end

function M.hideGameRadar(hide)
    if MOONDEV then return end
    if hide then
        if hideState then return end
        local m = mem()
        if m then
            local ok, cur = pcall(m.getuint8, DRAW_RADAR)
            if ok and cur == RET then
                -- Already stubbed by someone else: the radar is off and there
                -- is nothing of ours to undo later.
                hideState = 'foreign'
                log.warn("CHud::DrawRadar was already patched by another mod; leaving it as it is")
                return
            end
            if ok and pcall(m.setuint8, DRAW_RADAR, RET, true) and m.getuint8(DRAW_RADAR) == RET then
                savedByte, hideState = cur, 'patch'
                return
            end
        end
        displayRadar(false)
        hideState = 'flag'
        log.warn("could not patch CHud::DrawRadar; hiding the radar with opcode 0581 instead, so a script or SA-MP hiding the radar will not hide the mini map")
    else
        if hideState == 'patch' then
            local m = mem()
            if m and m.getuint8(DRAW_RADAR) == RET then
                m.setuint8(DRAW_RADAR, savedByte, true)
            end
        elseif hideState == 'flag' then
            displayRadar(true)
        end
        hideState, savedByte = nil, nil
    end
end

-- ---------------------------------------------------------------------------
-- Visibility
-- ---------------------------------------------------------------------------
--- Why the game would not draw its radar this frame, or nil when it would.
--- CHud::Draw's early-outs first, then its radar branch, then DrawRadar's.
--- Flashing is separate (flashOff): it is a per-frame blink, not a state.
function M.hiddenReason()
    if pMenuActive[0] ~= 0 or pActivateMenuNext[0] ~= 0 then return 'menu' end
    -- Idle skips Render2dStuff outright at NAME_FADE_IN, i.e. alpha 255.
    if pFadeAlpha[0] >= 255 then return 'fade' end
    if pReplayMode[0] == MODE_PLAYBACK then return 'replay' end
    if pTakePhoto[0] ~= 0 then return 'photo' end
    -- Frame 0 never has a world, and it is what both words read before the
    -- game (or moondev's zero-filled mapping) has written either.
    local frame = pFrameCounter[0]
    if frame ~= 0 and pCineyCamFrame[0] == frame then return 'cinematic' end
    if hideState ~= 'flag' then
        if pScriptNoRadar[0] ~= 0 then return 'script' end
    end
    if pWideScreen[0] ~= 0 then return 'widescreen' end
    -- Written by CHud::Draw every frame it reaches the radar branch, which it
    -- has whenever the tests above passed. Stale only in the 0581 fallback,
    -- where the branch is skipped because of us.
    if hideState ~= 'flag' and pDrawingVital[0] ~= 0 then return 'vitalstats' end
    local door = pExitEnterState[0]
    if door == 1 or door == 2 then return 'door' end
    if pRadarMode[0] == RADAR_MODE_OFF then return 'off' end
    return nil
end

--- True on the frames a flashing radar is blanked: `m_ItemToFlash ==
--- ITEM_RADAR && EachFrames(8)`, and EachFrames(n) is `(frame & n) == 0`.
function M.flashOff()
    return pItemToFlash[0] == ITEM_RADAR and bit.band(pFrameCounter[0], 8) == 0
end

--- DoFade draws over the HUD, so a fading screen takes the radar with it.
function M.alpha()
    local f = pFadeAlpha[0]
    if f ~= f or f <= 0 then return 1.0 end   -- NaN or clear
    if f >= 255 then return 0.0 end
    return 1.0 - f / 255
end

--- Display > Radar Mode: Blips Only. No map, no turfs, no disc, no flight
--- chrome - DrawRadar calls DrawBlips and returns.
function M.blipsOnly()
    return pRadarMode[0] == RADAR_MODE_BLIPS_ONLY
end

--- CGame::CanSeeOutSideFromCurrArea() && ped->GetAreaCode() == 0: the test
--- DrawMap and DisplayThisBlip both make. One of them alone is not enough.
function M.outside()
    if getActiveInterior() ~= 0 then return false end
    if doesCharExist(PLAYER_PED) and getCharActiveInterior(PLAYER_PED) ~= 0 then return false end
    return true
end

--- DrawMap's mapShouldDrawn: outside, and not blips-only.
function M.mapDrawn()
    return not M.blipsOnly() and M.outside()
end

--- CTheScripts::RadarZoomValue. While it is set, DrawCoordBlip treats every
--- short-range sprite as out of range.
function M.scriptZoom()
    return pRadarZoomValue[0]
end

-- ---------------------------------------------------------------------------
-- Radar range - the m_radarRange half of CRadar::DrawMap
-- ---------------------------------------------------------------------------
-- Not read from 0xBA8314: DrawMap is its only writer, and DrawMap never runs
-- while the game radar is hidden (RADAR_MEMORY.md has the whole story).
M.RADAR_MIN_RANGE = 180.0
M.RADAR_MAX_RANGE = 350.0
local RADAR_MIN_SPEED, RADAR_MAX_SPEED = 0.3, 0.9

M.MODEL_VORTEX = 539

function M.playerVehicle()
    if MOONDEV or not doesCharExist(PLAYER_PED) or not isCharInAnyCar(PLAYER_PED) then
        return nil
    end
    local car = storeCarCharIsInNoSave(PLAYER_PED)
    if not doesVehicleExist(car) then
        return nil
    end
    return car
end

-- FindPlayerSpeed reads CPhysical::m_vecMoveSpeed of the player's vehicle.
-- CEntity is 0x38 and CPhysical prepends m_nLastCollisionTime (0x38) plus its
-- flags word (0x3C), so the vector starts at 0x40. Per-frame velocity, the
-- unit RADAR_MIN_SPEED and RADAR_MAX_SPEED are in.
local function vehicleMoveSpeed(car)
    local ptr = getCarPointer(car)
    if ptr == nil or ptr == 0 then
        return 0
    end
    local v = ffi.cast("float*", ptr + 0x40)
    return math.sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2])
end

--- World radius of the radar circle. Not ported: the remote-controlled-player
--- branch (SA-MP drives RC vehicles directly, not in remote mode).
function M.range()
    local car = M.playerVehicle()
    if car == nil then
        local zoom = pRadarZoomValue[0]
        return M.RADAR_MIN_RANGE - zoom
    end

    local model = getCarModel(car)
    if isThisModelAPlane(model) and model ~= M.MODEL_VORTEX then
        -- Yes, altitude, not speed - the original names it speedZ and divides
        -- the plane's z by 200, so the radar zooms out as you climb.
        local _, _, z = getCarCoordinates(car)
        local speedZ = z / 200.0
        if speedZ < RADAR_MIN_SPEED then
            return M.RADAR_MAX_RANGE - 10.0
        elseif speedZ < RADAR_MAX_SPEED then
            return (speedZ - RADAR_MIN_SPEED) * (1.0 / 60.0) + (M.RADAR_MAX_RANGE - 10.0)
        end
        return M.RADAR_MAX_RANGE
    end

    local speed = vehicleMoveSpeed(car)
    if speed < RADAR_MIN_SPEED then
        return M.RADAR_MIN_RANGE
    elseif speed >= RADAR_MAX_SPEED then
        return M.RADAR_MAX_RANGE
    end
    return (speed - RADAR_MIN_SPEED) * (850.0 / (RADAR_MIN_SPEED * 10.0)) + M.RADAR_MIN_RANGE
end

-- ---------------------------------------------------------------------------
-- Zoom presets
-- ---------------------------------------------------------------------------
--[[
    A preset is a MULTIPLIER on the range above, never a replacement for it.

    An override would pin the mini map to one radius and throw away the one
    thing the original radar does with its scale - pull out as you speed up and
    as a plane climbs. A multiplier keeps that and scales it: at 1.0 the mini
    map is the game's radar exactly, and "far" still breathes with your speed,
    just further out. It also keeps the short-range test honest, since that
    compares against the radius actually on screen.

    The eased value moves in LOG space, so a step from 0.6 to 1.0 takes as long
    as 1.0 to 1.67 - each press reads as the same amount of zoom, however far
    apart the presets are. ZOOM_TAU is the time constant: ~95% there in three
    of them, about the half second GTA V takes.
]]
local ZOOM_TAU = 0.12
local zoomLog     -- log of the eased multiplier; nil until the first frame

function M.easeZoom(target, dt)
    if not target or target <= 0 then target = 1.0 end
    local want = math.log(target)
    if zoomLog == nil or dt == nil or dt > 1 then
        -- First frame, or a stall (alt-tab, load): land rather than crawl.
        zoomLog = want
    elseif dt > 0 then
        zoomLog = zoomLog + (want - zoomLog) * (1 - math.exp(-dt / ZOOM_TAU))
        if math.abs(want - zoomLog) < 1e-4 then zoomLog = want end
    end
    return math.exp(zoomLog)
end

return M
