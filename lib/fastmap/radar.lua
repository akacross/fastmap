--[[
    fastmap.radar - the game's own radar state, so the mini map shows, hides
    and scales exactly when GTA:SA's radar would. Every condition is a port
    from gta-reversed (CHud::Draw, CHud::DrawRadar, CRadar::DrawMap) and every
    address from its StaticRef declarations or header offsets; the table is
    docs/RADAR_PARITY.md (keep the two in step).

      hiddenReason / flashOff / alpha / blipsOnly / mapDrawn
                        whether and how the radar is drawn this frame
      range             CRadar::m_radarRange, recomputed from live state
      hideGameRadar     keeping the game's own radar off while ours is up
      easeZoom          the smoothed zoom-preset multiplier

    moondev's game range is zero-filled: visible, "map and blips", not faded,
    not flashing.
]]

local ffi = require('ffi')
local bit = require('bit')

local M = { _VERSION = '0.1.4' }
local platform = require('akacross.platform')
local ptr = platform.ptr   -- the address on 32-bit, ReSAMP's own variable on 64-bit

-- ---------------------------------------------------------------------------
-- Addresses (docs/RADAR_PARITY.md)
-- ---------------------------------------------------------------------------
-- FrontEndMenuManager is 0xBA6748 (MenuManager.cpp:21). Offsets counted from
-- MenuManager.h: m_bHudOn +0x21 and m_nRadarMode +0x24 are the two bytes
-- SA-MP's radar toggle writes, which pins the count.
local pMenuActive       = ptr('uint8_t*', 0xBA67A4)  -- m_bMenuActive, +0x5C
local pActivateMenuNext = ptr('uint8_t*', 0xBA677B)  -- m_bActivateMenuNextFrame, +0x33
local pRadarMode        = ptr('int32_t*', 0xBA676C)  -- m_nRadarMode, +0x24

-- TheCamera is 0xB6F028 (Camera.cpp:10). m_bWideScreenOn is the 38th of the
-- bools that open CCamera after CPlaceable (0x18); m_fFadeAlpha is the float
-- after the header's own field_BF8.
local pWideScreen       = ptr('uint8_t*', 0xB6F065)  -- +0x3D
local pFadeAlpha        = ptr('float*',   0xB6FC24)  -- +0xBFC

local pScriptNoRadar    = ptr('uint8_t*', 0xBAA3FB)  -- CHud::bScriptDontDisplayRadar
local pItemToFlash      = ptr('int16_t*', 0xBAB1DC)  -- CHud::m_ItemToFlash (eHudItem : int16)
local pDrawingVital     = ptr('uint8_t*', 0xBAB1DE)  -- CHud::bDrawingVitalStats
local pExitEnterState   = ptr('int32_t*', 0x96A7CC)  -- CEntryExitManager::ms_exitEnterState
local pReplayMode       = ptr('int8_t*',  0xA43088)  -- CReplay::Mode (eReplayMode : int8)
local pTakePhoto        = ptr('uint8_t*', 0xC8A7C1)  -- CWeapon::ms_bTakePhoto
local pCineyCamFrame    = ptr('uint32_t*', 0xB6EC40) -- gbCineyCamProcessedOnFrame
local pFrameCounter     = ptr('uint32_t*', 0xB7CB4C) -- CTimer::m_FrameCounter
local pRadarZoomValue   = ptr('uint8_t*', 0xA444A3)  -- CTheScripts::RadarZoomValue

local RADAR_MODE_BLIPS_ONLY, RADAR_MODE_OFF = 1, 2
local ITEM_RADAR = 8
local MODE_PLAYBACK = 1

-- ---------------------------------------------------------------------------
-- Hiding the game's radar
-- ---------------------------------------------------------------------------
--[[
    Not displayRadar: opcode 0581 writes CHud::bScriptDontDisplayRadar, which
    hiddenReason must READ (SA-MP and scripts hide the radar through it). So
    CHud::DrawRadar (0x58A330, Hud.cpp:47) gets a `ret` while the mini map
    stands in; CHud::Draw still runs every branch (bDrawingVitalStats stays
    live). samp.dll swaps the CALL in CHud::Draw for a wrapper around
    `mov edx, 0x58A330; call edx`, harmless when the callee returns at once.
    The saved byte goes back only while the patch is still `ret` (never tear
    a later hook). If patching fails, displayRadar is the fallback, and then
    hiddenReason must not read the script flag.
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
                -- Already stubbed by someone else: nothing of ours to undo.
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
    -- Frame 0 never has a world (and both words read 0 before the game, or
    -- moondev, writes them).
    local frame = pFrameCounter[0]
    if frame ~= 0 and pCineyCamFrame[0] == frame then return 'cinematic' end
    if hideState ~= 'flag' then
        if pScriptNoRadar[0] ~= 0 then return 'script' end
    end
    if pWideScreen[0] ~= 0 then return 'widescreen' end
    -- Written by CHud::Draw each frame it reaches the radar branch; stale only in
    -- the 0581 fallback, where we skip that branch.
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

--- The game is flashing the radar (flashOff() blanks it every other 8 frames).
function M.flashing()
    return pItemToFlash[0] == ITEM_RADAR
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
-- Not read from 0xBA8314: DrawMap is its only writer, and it never runs while
-- the game radar is hidden (RADAR_MEMORY.md).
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

-- FindPlayerSpeed reads CPhysical::m_vecMoveSpeed: CEntity is 0x38, CPhysical
-- adds m_nLastCollisionTime (0x38) and a flags word (0x3C), so the vector is
-- at 0x40. Per-frame velocity (RADAR_MIN_SPEED / RADAR_MAX_SPEED's unit).
local function vehicleMoveSpeed(car)
    if platform.x64 then return getCarSpeed(car) / 50 end   -- m/s to per-frame
    local ptr = getCarPointer(car)
    if ptr == nil or ptr == 0 then
        return 0
    end
    local v = ffi.cast("float*", ptr + 0x40)
    return math.sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2])
end

--- World radius of the radar circle. Not ported: the remote-controlled-player
--- branch (SA-MP drives RC vehicles directly). Unlike the game, a passenger
--- gets the on-foot range: only the driver's speed or altitude pulls it out.
function M.range()
    local car = M.playerVehicle()
    if car == nil or getDriverOfCar(car) ~= PLAYER_PED then
        local zoom = pRadarZoomValue[0]
        return M.RADAR_MIN_RANGE - zoom
    end

    local model = getCarModel(car)
    if isThisModelAPlane(model) and model ~= M.MODEL_VORTEX then
        -- Altitude, not speed: the original's speedZ divides the plane's z by
        -- 200, so the radar zooms out as you climb.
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
-- A preset MULTIPLIES the range (1.0 is the game's radar), so the mini map still
-- pulls out with speed and altitude, and the short-range test compares against
-- the radius on screen. The ease runs in LOG space (each step reads as the same
-- zoom); ZOOM_TAU puts it ~95% there in three, about GTA V's half second.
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
