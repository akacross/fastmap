--[[
    autobind.gps - GPS routing for autobind's FastMap.

    Public surface (the whole module is reached through this table):

        Gps.isReady()                                  -> bool
        Gps.setDestination(x, y, z [, label])          -> ok, err
        Gps.setDestinationByName(query)                -> ok, matches|err
        Gps.routeToWaypoint()                          -> ok, err
        Gps.routeToPlayer(playerId)                    -> ok, err
        Gps.routeToLast()                              -> ok, err
        Gps.clear()
        Gps.getRoute()                                 -> { points, totalDistance,
                                                            remainingDistance, eta, nextTurn }
        Gps.onArrival(fn) / Gps.onRecalculate(fn)

    Naming: the module table is `gpsM` at the require site and the persisted
    config table is the `Gps` global, following the Speedo/Gearbox pattern. The
    existing `FastMap` global and lib/autobind/fastmap.lua keep their meaning -
    this draws onto them, it does not replace them.

    Nothing here touches the network. It reads the game's own radar trace array
    to find the map waypoint and it reads path nodes off disk; it sends no
    packets and hooks nothing.
]]

local ffi = require('ffi')
-- MoonLoader exposes `bit` as a global; plain LuaJIT (the host test runner)
-- does not. Bind it either way.
local bit = rawget(_G, 'bit') or require('bit')

local nodesM  = require('fastmap.gps.nodes')
local astarM  = require('fastmap.gps.astar')
local routeM  = require('fastmap.gps.route')
local poiM    = require('fastmap.gps.poi')
local cfgM    = require('fastmap.gps.config')
local renderM = require('fastmap.gps.render_map')

local M = { _VERSION = '0.1.1' }  -- 0.1.1: logs through akacross.log, never print

local band = bit.band
local sqrt, floor, max, min = math.sqrt, math.floor, math.max, math.min

-- ---------------------------------------------------------------------------
-- Game memory
--
-- One struct, and it is read-only. The address table:
--
--   symbol                    address     what
--   CRadar::ms_RadarTrace     0xBA86F0    175 x 0x28, the radar blips
--
-- Verified two ways: gta-reversed's Radar.h declares it at that address with
-- VALIDATE_SIZE(tRadarTrace, 0x28), and 0xBA86F0 + 175 * 0x28 == 0xBAA248,
-- which is exactly where vec2DRadarOrigin begins - the next symbol is butted
-- against the array, so neither the base nor the count can be off. The same
-- table and the same reasoning are in docs/RADAR_MEMORY.md.
--
-- The type is named gpsRadarTrace rather than tRadarTrace because
-- autobind.fastmap already cdef'd that name into this Lua state and ffi.cdef
-- refuses to redefine a struct tag.
-- ---------------------------------------------------------------------------
ffi.cdef[[
typedef struct {
    uint32_t colour;         /* 0x00 - SA-MP stores the player id here on player blips */
    uint32_t entityHandle;   /* 0x04 */
    float    x, y, z;        /* 0x08 - only valid on coord blips */
    uint16_t counter;        /* 0x14 */
    uint16_t _pad0;
    float    sphereRadius;   /* 0x18 */
    uint16_t blipSize;       /* 0x1C */
    uint16_t _pad1;
    uint32_t entryExit;      /* 0x20 */
    int8_t   sprite;         /* 0x24 */
    uint8_t  flags1;         /* 0x25 */
    uint8_t  flags2;         /* 0x26 */
    uint8_t  _pad2;
} gpsRadarTrace;
]]
assert(ffi.sizeof('gpsRadarTrace') == 0x28, 'gps: gpsRadarTrace must be 0x28 bytes')

local RADAR_TRACE_ADDR   = 0xBA86F0
local RADAR_TRACE_COUNT  = 175
local RADAR_SPRITE_WAYPOINT = 41
local TRACE_FLAG_TRACKING = 0x02       -- m_Flags1, the slot-is-live bit
local BLIP_TYPE_COORD = 4              -- eBlipType, m_Flags2 bits 2..5

local radarTrace = nil
local function traces()
    if radarTrace == nil then
        -- MOONDEV is the entry's desktop-runtime flag: calling into game
        -- memory there is fatal, so the whole layer stays nil and every
        -- consumer below treats that as "no waypoint".
        if MOONDEV then return nil end
        local ok, ptr = pcall(ffi.cast, 'gpsRadarTrace*', RADAR_TRACE_ADDR)
        if not ok then return nil end
        radarTrace = ptr
    end
    return radarTrace
end

-- ---------------------------------------------------------------------------
-- State
-- ---------------------------------------------------------------------------
local state = {
    ready = false,
    building = false,
    failed = nil,          -- human-readable reason FastMap GPS is disabled
    graphs = nil,          -- { veh = ..., ped = ... }
    dir = nil,
    stats = nil,

    pending = nil,         -- in-flight A* { st, label, dest, isRecalc }
    route = nil,
    queued = nil,          -- a request made before the graph was ready

    speed = routeM.newSpeedTracker(),
    lastTick = nil,
    frame = 0,

    onArrival = {},
    onRecalculate = {},

    poiLoaded = false,
    poiHarvested = false
}

local paths = { cache = nil, poi = nil }

-- The script's logger, area `gps` (/fm log gps); a console logger when the
-- module runs on its own (the host tests).
local logGps = require('akacross.log').scope('gps')
local function log(fmt, ...)
    local msg = select('#', ...) > 0 and string.format(fmt, ...) or fmt
    if type(debugMessage) == 'function' then
        debugMessage('[gps] ' .. msg, true, true)
    else
        logGps.info('%s', msg)
    end
end

local function chat(fmt, ...)
    local msg = select('#', ...) > 0 and string.format(fmt, ...) or fmt
    if type(formattedAddChatMessage) == 'function' then
        formattedAddChatMessage(msg)
    else
        log(msg)
    end
end

local function fire(list, ...)
    for _, fn in ipairs(list) do
        local ok, err = pcall(fn, ...)
        if not ok then log('callback error: %s', tostring(err)) end
    end
end

-- ---------------------------------------------------------------------------
-- Player position
-- ---------------------------------------------------------------------------
local function playerPos()
    if MOONDEV then return nil end
    local ok, ped = pcall(function() return PLAYER_PED end)
    if not ok or not ped then return nil end
    if not doesCharExist(ped) then return nil end
    local ok2, x, y, z = pcall(getCharCoordinates, ped)
    if not ok2 then return nil end
    return x, y, z
end

--[[
    What the player is travelling in, as the weight/snap mode astar and
    findClosestNode take. Mirrors the decisions GTA-GPS-Redux feeds into
    CPathFind::DoPathSearch from the vehicle class:

      boat     -> water routing (its `waterPath` argument)
      bicycle  -> roads, but one-way ignored (GPS-Redux passes
                  sameLaneOnly=false for VEHICLE_BMX)
      on foot  -> the PED path network if it has been built, which is a
                  different graph entirely: pavements, alleys and shortcuts
                  rather than carriageways. Falls back to the road graph when
                  Gps.PedGraph is off.
      else     -> normal road rules, motorbikes included

    The three BMX models are the whole of SA's VEHICLE_BMX class, which is why
    they can be listed rather than tested - MoonLoader exposes
    isThisModelABoat/ACar/APlane/AHeli but has no bicycle predicate.
]]
local BICYCLE_MODELS = { [481] = true, [509] = true, [510] = true }

local function travelMode()
    if MOONDEV or not Gps.AutoTravelMode[0] then return 'road' end
    local ok, ped = pcall(function() return PLAYER_PED end)
    if not ok or not ped or not doesCharExist(ped) then return 'road' end
    if not isCharInAnyCar(ped) then return 'foot' end
    local car = storeCarCharIsInNoSave(ped)
    if not car or not doesVehicleExist(car) then return 'road' end
    local ok2, model = pcall(getCarModel, car)
    if not ok2 or not model then return 'road' end
    if BICYCLE_MODELS[model] then return 'free' end
    local okb, boat = pcall(isThisModelABoat, model)
    if okb and boat then return 'water' end
    return 'road'
end

--[[
    The graph and the weight mode a travel mode implies.

    On foot the right answer is the ped network, not the roads: it is a
    separate 37,650-node graph in the same files, and it is what pavements and
    alleys live in. It is only there when Gps.PedGraph is on, because it costs
    another ~1.8 MB, so this falls back to the roads when it is not.

    'free' is the weight mode for anything not driving in a lane - one-way
    rules off, no lane offset.
]]
local function graphFor(mode)
    local gs = state.graphs
    if not gs then return nil, 'road' end
    if mode == 'foot' and gs.ped and gs.ped.count > 0 then
        return gs.ped, 'free', 'ped'
    end
    if mode == 'foot' or mode == 'free' then return gs.veh, 'free', 'road' end
    return gs.veh, mode, 'road'
end

--[[
    The unit vector the player is facing, or nil.

    CPlaceable::GetHeading is `atan2(-fwd.x, fwd.y)`, so inverting it gives
    forward = (-sin, cos) with the angle in radians. MoonLoader hands the angle
    back in degrees. In a vehicle the vehicle's own heading is what matters -
    on a bike or in a car the ped can be facing slightly elsewhere.
]]
local function playerHeading()
    if MOONDEV or not Gps.HeadingBias[0] then return nil end
    local ok, ped = pcall(function() return PLAYER_PED end)
    if not ok or not ped or not doesCharExist(ped) then return nil end

    local deg
    if isCharInAnyCar(ped) then
        local car = storeCarCharIsInNoSave(ped)
        if car and doesVehicleExist(car) then
            local ok2, h = pcall(getCarHeading, car)
            if ok2 then deg = h end
        end
    end
    if not deg then
        local ok3, h = pcall(getCharHeading, ped)
        if ok3 then deg = h end
    end
    if not deg then return nil end
    local r = math.rad(deg)
    return -math.sin(r), math.cos(r)
end

local function playerSpeedMs()
    if MOONDEV then return nil end
    local ok, ped = pcall(function() return PLAYER_PED end)
    if not ok or not ped or not doesCharExist(ped) then return nil end
    if isCharInAnyCar(ped) then
        local car = storeCarCharIsInNoSave(ped)
        if car and doesVehicleExist(car) then
            local ok2, s = pcall(getCarSpeed, car)
            if ok2 then return s end
        end
    end
    local ok3, s = pcall(getCharSpeed, ped)
    if ok3 then return s end
    return nil
end

-- ---------------------------------------------------------------------------
-- Graph lifecycle
-- ---------------------------------------------------------------------------

local function graphMemoryKB(g)
    if not g then return 0 end
    local n, m, k = g.count, g.linkCount, g.naviCount
    -- px/py/pz/flags/linkOff = 4 bytes each, flood/width = 1, links = 13/entry,
    -- navi = 7/entry.
    local bytes = n * (4 * 4) + (n + 1) * 4 + n * 2 + m * 13 + k * 7
    return floor(bytes / 1024)
end

local function adoptBuild(built, fromCache)
    state.graphs = { veh = built.veh, ped = built.ped, _anchor = built._anchor }
    state.dir = built.dir
    state.ready = true
    state.building = false
    state.failed = nil
    state.stats = built.stats or {
        vehNodes = built.veh.count, vehLinks = built.veh.linkCount,
        navi = built.veh.naviCount,
        pedNodes = built.ped and built.ped.count or 0,
        pedLinks = built.ped and built.ped.linkCount or 0
    }
    state.stats.memKB = graphMemoryKB(built.veh) + graphMemoryKB(built.ped)
    state.stats.fromCache = fromCache and true or false
end

--[[
    The loader. Runs in its own thread so the render thread never sees it:
    the coroutine yields whenever it has spent Gps.FrameBudgetMs inside a
    frame, and this loop wait(0)s on every yield.
]]
local function loaderThread()
    -- state.building was already set by M.start(); every exit path below has to
    -- clear it.
    local t0 = os.clock()

    local dir, derr = nodesM.resolvePathsDir()
    if not dir then
        state.building = false
        state.failed = derr
        log('disabled: %s', derr)
        return
    end

    -- Cache first. The fingerprint read is 64 small reads; if it matches, the
    -- whole graph arrives as one file read and a handful of pointer casts.
    if Gps.UseCache[0] then
        local fp = nodesM.fingerprint(dir)
        local cached, cerr = nodesM.readCache(paths.cache, fp)
        if cached then
            cached.dir = dir
            adoptBuild(cached, true)
            log('graph from cache in %.0f ms (%d veh nodes, %d links, %d KB)',
                (os.clock() - t0) * 1000, cached.veh.count, cached.veh.linkCount,
                state.stats.memKB)
            return
        end
        log('cache miss (%s), parsing NODES', tostring(cerr))
    end

    local co = nodesM.createBuilder({
        dir = dir,
        pedGraph = Gps.PedGraph[0],
        budgetMs = Gps.FrameBudgetMs[0]
    })

    while true do
        local ok, a, b = coroutine.resume(co)
        if not ok then
            state.building = false
            state.failed = 'graph build error: ' .. tostring(a)
            log(state.failed)
            return
        end
        if coroutine.status(co) == 'dead' then
            if not a then
                state.building = false
                state.failed = tostring(b or 'unknown parse failure')
                log('disabled: %s', state.failed)
                return
            end
            adoptBuild(a, false)
            local d = a.stats.dropped
            log('graph built in %.0f ms (%d veh nodes, %d links, %d navi, %d KB)',
                (os.clock() - t0) * 1000, a.veh.count, a.veh.linkCount, a.veh.naviCount,
                state.stats.memKB)
            if d.crossType + d.badArea + d.badNavi > 0 then
                log('dropped links: %d cross-type, %d out-of-range, %d bad navi',
                    d.crossType, d.badArea, d.badNavi)
            end
            if Gps.UseCache[0] then
                local wok, werr = nodesM.writeCache(paths.cache, a)
                if wok then log('cache written (%d KB)', floor(werr / 1024))
                else log('cache write failed: %s', tostring(werr)) end
            end
            return
        end
        wait(0)
    end
end

-- ---------------------------------------------------------------------------
-- POI
-- ---------------------------------------------------------------------------

local function loadPoi()
    if state.poiLoaded then return end
    local ok = poiM.load(paths.poi)
    if not ok then
        poiM.seedBuiltins()
    end
    state.poiLoaded = true
end

--[[
    Adopt the game's own zone names. getSubZoneName resolves the GXT key at a
    position, so asking it at each zone centroid turns the 169 built-in keys
    into display names in whatever language the client's GXT is - which is also
    what makes non-English location names match without shipping a dictionary.
]]
local function harvestZoneNames()
    if state.poiHarvested or MOONDEV then return end
    if type(getSubZoneName) ~= 'function' then return end
    local n = poiM.applyZoneNames(function(x, y)
        local name = getSubZoneName(x, 5.0, y)
        if not name or #name == 0 then
            name = getZoneName(x, 5.0, y)
        end
        return name
    end)
    state.poiHarvested = true
    if n > 0 then
        poiM.save(paths.poi)
        log('resolved %d zone names from the game and wrote %s', n, paths.poi)
    end
end

-- ---------------------------------------------------------------------------
-- Destination resolution
-- ---------------------------------------------------------------------------

-- The live map waypoint, from the radar trace array. A waypoint is a coord
-- blip carrying RADAR_SPRITE_WAYPOINT; CRadar::DrawBlips gives it its own
-- sweep of the array precisely because it is a special case.
function M.getWaypoint()
    local t = traces()
    if not t then return nil end
    for i = 0, RADAR_TRACE_COUNT - 1 do
        local tr = t[i]
        if band(tr.flags1, TRACE_FLAG_TRACKING) ~= 0 and tr.sprite == RADAR_SPRITE_WAYPOINT then
            return tr.x, tr.y, tr.z
        end
    end
    return nil
end

-- Last known position of a SA-MP player. Streamed players come from the ped
-- pool; off-stream ones only exist as a BLIP_COORD trace whose m_nColour holds
-- the player id, which is SA-MP's own convention (see docs/RADAR_MEMORY.md).
function M.getPlayerPosition(playerId)
    if MOONDEV then return nil end
    local ok, exists, ped = pcall(sampGetCharHandleBySampPlayerId, playerId)
    if ok and exists and ped and doesCharExist(ped) then
        local ok2, x, y, z = pcall(getCharCoordinates, ped)
        if ok2 then return x, y, z end
    end
    local t = traces()
    if not t then return nil end
    for i = 0, RADAR_TRACE_COUNT - 1 do
        local tr = t[i]
        if band(tr.flags1, TRACE_FLAG_TRACKING) ~= 0
           and band(bit.rshift(tr.flags2, 2), 0xF) == BLIP_TYPE_COORD
           and tr.colour == playerId then
            return tr.x, tr.y, tr.z
        end
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- Routing
-- ---------------------------------------------------------------------------

local function abort()
    state.pending = nil
end

local function startSearch(destX, destY, destZ, label, isRecalc, destZKnown)
    local mode = travelMode()
    local g, weightMode, graphName = graphFor(mode)
    if not g then return false, 'the road graph is not loaded yet' end

    local px, py, pz = playerPos()
    if not px then return false, 'your position is not available yet' end

    local snap = Gps.SnapRadius[0]
    local zTol = Gps.SnapZTolerance[0]
    -- A boat has to snap to the water nodes it is actually floating on, so the
    -- land-only filter is dropped in that mode.
    local excludeWater = mode ~= 'water'

    -- Your own height is real and accurate, so snap on your own deck. Without
    -- the gate, standing on the street under the elevated freeway snapped to
    -- the freeway 14 units up and the route started on a motorway you cannot
    -- get onto from there.
    -- Facing direction feeds both the snap and the first link of the search,
    -- so a route does not open by telling you to turn round.
    local hx, hy = playerHeading()
    local hw = Gps.HeadingWeight[0]
    --[[
        The START stays a single node, unlike the destination.

        A shortlist works at the far end because any of those nodes is a fine
        place to arrive. It does not work here: the seed cost for a candidate
        is the straight-line distance to it, and that badly understates what it
        costs to actually GET there - a node on the opposite carriageway is 19
        units away and a U-turn's drive. Letting the search choose freely made
        routes start up to 37 units from the player, outside the corridor,
        which reads as being off-route the moment the route appears.

        The heading bias is what disambiguates this end, and unlike a shortlist
        it is measured: it changes which way the route leaves in 4% of cases at
        a worst cost of +26 units.
    ]]
    local startIdx = nodesM.findClosestNode(g, px, py, pz, snap, excludeWater, 'deck', zTol,
        hx, hy, hw)
    if startIdx < 0 then
        return false, string.format('no road within %.0f units of you', snap)
    end
    -- Kept for the log and /gpsdiag. A large distance or height delta here is
    -- the signature of "there is no road where I am standing", which is what
    -- makes a route appear to start up a wall.
    state.lastSnap = {
        candidates = 1,
        goalCandidates = 1,   -- filled in once the destination shortlist exists
        dist = math.sqrt((g.px[startIdx] - px) ^ 2 + (g.py[startIdx] - py) ^ 2),
        dz = g.pz[startIdx] - pz,
        mode = mode,
        highway = band(g.flags[startIdx], 0x2000) ~= 0
    }

    -- The destination is a different problem. A map waypoint carries whatever
    -- z the click produced (routinely 0) and a POI is a zone centroid with no
    -- height at all, so height is IGNORED rather than trusted - feeding a fake
    -- z into a 3D search biases the result towards whichever road nearby sits
    -- lowest. Only a caller that says its z is real gets the deck treatment.
    local goalList = nodesM.findClosestNodes(g, destX, destY, destZ or 0, snap * 2.5, excludeWater,
        destZKnown and 'deck' or 'flat', zTol, nil, nil, nil, Gps.SnapCandidates[0])
    if #goalList == 0 then
        return false, string.format('no road within %.0f units of that destination', snap * 2.5)
    end
    local goalIdx = goalList[1]
    state.lastSnap.goalCandidates = #goalList
    if #goalList == 1 and startIdx == goalIdx then
        return false, 'you are already there'
    end

    local st, err = astarM.begin(g, startIdx, goalList, astarM.weightsFrom(Gps, weightMode),
        hx, hy, { destX, destY, destZ or 0 })
    if not st then return false, err end

    state.pending = {
        st = st,
        label = label,
        dest = { x = destX, y = destY, z = destZ or 0 },
        fromWaypoint = state.requestFromWaypoint and true or false,
        destZKnown = destZKnown and true or false,
        mode = mode,
        weightMode = weightMode,
        graph = g,
        graphName = graphName,
        isRecalc = isRecalc and true or false,
        started = os.clock()
    }
    return true
end

--[[
    Public: route to a world position.

    zKnown says whether `z` is a real height or a placeholder. It decides
    whether the destination snaps on its own deck or with height ignored, which
    on a map with stacked roads is the difference between the road you meant and
    the one underneath it. Callers that got their z from the world (a player's
    coordinates, an explicit /gps x y z) pass true; a map click or a zone
    centroid passes false, which is also the default.
]]
function M.setDestination(x, y, z, label, zKnown)
    if not Gps.Enable[0] then return false, 'FastMap GPS is disabled' end
    if state.failed then return false, state.failed end
    if not state.ready then
        state.queued = { x = x, y = y, z = z, label = label, zKnown = zKnown }
        return true, 'graph still loading, the route will start when it is ready'
    end
    local ok, err = startSearch(x, y, z, label, false, zKnown)
    if ok then
        Gps.LastDest[0], Gps.LastDest[1], Gps.LastDest[2] = x, y, z or 0
        Gps.LastValid[0] = true
        Gps.LastZKnown[0] = zKnown and true or false
        local l = label or string.format('%.0f, %.0f', x, y)
        ffi.copy(Gps.LastLabel, l:sub(1, 63))
        Gps.LastLabel[min(#l, 63)] = 0
    end
    return ok, err
end

--[[
    Public: route by name. Returns (true) on a decisive match, or
    (false, matches) with the ranked shortlist when it is ambiguous, or
    (false, "string") on a hard failure. The caller tells them apart by type.
]]
function M.setDestinationByName(query)
    if not Gps.Enable[0] then return false, 'FastMap GPS is disabled' end
    loadPoi()
    harvestZoneNames()

    local best, matches = poiM.resolve(query, {
        threshold = Gps.MatchThreshold[0],
        margin = Gps.MatchDecisiveMargin[0],
        maxResults = Gps.MatchMaxResults[0]
    })
    if not best then
        if #matches == 0 then
            return false, string.format('no destination matches "%s"', query)
        end
        return false, matches
    end
    -- A POI is a zone centroid: it has no height, so it must not pretend to.
    return M.setDestination(best.x, best.y, 0, best.name, false)
end

function M.routeToWaypoint()
    local x, y, z = M.getWaypoint()
    if not x then return false, 'no map waypoint is set' end
    -- A waypoint dropped on the map carries whatever z the click produced,
    -- which is routinely 0 and never the height of the road under it.
    state.requestFromWaypoint = true
    local ok, err = M.setDestination(x, y, z, 'Waypoint', false)
    state.requestFromWaypoint = false
    return ok, err
end

function M.routeToPlayer(playerId)
    local x, y, z = M.getPlayerPosition(playerId)
    if not x then return false, 'that player has no known position' end
    local name = playerId
    if type(sampGetPlayerNickname) == 'function' then
        local ok, n = pcall(sampGetPlayerNickname, playerId)
        if ok and n then name = n end
    end
    -- A player's position is a real world position, height included.
    return M.setDestination(x, y, z, tostring(name), true)
end

function M.routeToLast()
    if not Gps.LastValid[0] then return false, 'no previous destination' end
    local label = ffi.string(Gps.LastLabel)
    return M.setDestination(Gps.LastDest[0], Gps.LastDest[1], Gps.LastDest[2],
        #label > 0 and label or nil, Gps.LastZKnown[0])
end

function M.clear()
    abort()
    state.route = nil
end

function M.isReady() return state.ready end
function M.isBuilding() return state.building end
function M.failure() return state.failed end
function M.graphStats() return state.stats end

function M.getRoute()
    local r = state.route
    if not r then return nil end
    return {
        points = r.pts,
        pointCount = r.n,
        totalDistance = r.total,
        remainingDistance = r.remaining,
        travelled = r.travelled,
        eta = routeM.eta(r, state.speed, Gps),
        nextTurn = routeM.nextTurn(r),
        label = r.label,
        destination = r.dest,
        offRoute = r.offDist
    }
end

function M.onArrival(fn) state.onArrival[#state.onArrival + 1] = fn end
function M.onRecalculate(fn) state.onRecalculate[#state.onRecalculate + 1] = fn end

-- ---------------------------------------------------------------------------
-- Tick
-- ---------------------------------------------------------------------------

local function finishSearch(pending)
    local nodes, count, links = astarM.reconstruct(pending.st)
    if not nodes or count < 2 then
        chat('GPS: could not build a route (path reconstruction failed).')
        return
    end
    local r, err = routeM.build(pending.graph, nodes, count, links,
        routeM.optsFrom(Gps, pending.weightMode))
    if not r then
        chat('GPS: %s', tostring(err))
        return
    end
    r.label = pending.label
    -- Keep the requested destination, not the snapped node: the HUD should say
    -- where you asked to go and the arrival test should use that point.
    r.dest.x, r.dest.y, r.dest.z = pending.dest.x, pending.dest.y, pending.dest.z
    r.destZKnown = pending.destZKnown
    r.fromWaypoint = pending.fromWaypoint
    r.mode = pending.mode
    r.weightMode = pending.weightMode
    r.lastRecalc = os.clock()

    -- Snap once immediately. Without this the route draws whole - including the
    -- part already behind the player - until the first scheduled progress
    -- update, which is up to Gps.ResnapFrames frames away.
    local px, py = playerPos()
    if px then
        routeM.updateProgress(r, px, py, routeM.optsFrom(Gps, pending.weightMode))
        -- The corridor is measured from what this route managed, not from
        -- zero. Parked 60 units from the nearest road, every possible route
        -- starts 60 units away, and a flat corridor would call that "off
        -- route" forever and recompute the same thing every few seconds.
        r.baseOffDist = r.offDist
    end

    state.route = r

    -- `ms` is wall clock from request to route, so it counts the frames waited
    -- as well as the work. `slices` and `chunk` are what separate the two: a
    -- high slice count with a low chunk means the search is being starved by
    -- the frame budget, not by the size of the graph.
    local ms = (os.clock() - pending.started) * 1000
    local st = pending.st
    if pending.isRecalc then
        fire(state.onRecalculate, M.getRoute())
        log('recalculated: %d pts, %.0f units, %d expanded over %d slices (chunk %d), %.0f ms',
            r.n, r.total, st.expanded, st.slices, st.chunk, ms)
    else
        chat(string.format('GPS: %s - %s, %s',
            r.label or 'destination',
            routeM.formatDistance(r.total, Gps.Units[0] == 1),
            routeM.formatEta(routeM.eta(r, state.speed, Gps))))
        local snap = state.lastSnap
        log('route(%s/%s): %d pts from %d nodes, %.0f units, start %.0f away %+.1f z%s (%d/%d cands), %d expanded over %d slices (chunk %d), %.0f ms',
            r.mode or 'road', pending.graphName or 'road', r.n, r.nodeCount, r.total,
            snap and snap.dist or 0, snap and snap.dz or 0,
            (snap and snap.highway) and ' HIGHWAY' or '',
            snap and snap.candidates or 1, snap and snap.goalCandidates or 1,
            st.expanded, st.slices, st.chunk, ms)
        -- Say it out loud when the route cannot start where you are: otherwise
        -- the line simply appears somewhere else and looks like a bug.
        if snap and snap.dist > Gps.CorridorWidth[0] then
            chat(string.format('GPS: no road right here - the route starts %s away%s.',
                routeM.formatDistance(snap.dist, Gps.Units[0] == 1),
                math.abs(snap.dz) > Gps.SnapZTolerance[0] and ' and on a different level' or ''))
        end
    end
end

--[[
    One frame of work: pump an in-flight search, then update the live route.

    Both halves are bounded. The search gets Gps.MaxExpandPerFrame expansions
    or Gps.FrameBudgetMs of wall clock, whichever comes first, and resumes next
    frame with its state intact. The progress update only runs every
    Gps.ResnapFrames frames, because snapping to the polyline is the only
    O(route length) thing in here.
]]
function M.tick()
    if not Gps or not Gps.Enable[0] then return end
    state.frame = state.frame + 1

    local now = os.clock()
    local dt = state.lastTick and (now - state.lastTick) or 0
    state.lastTick = now

    -- A request made before the graph finished loading.
    if state.queued and state.ready then
        local q = state.queued
        state.queued = nil
        local ok, err = M.setDestination(q.x, q.y, q.z, q.label, q.zKnown)
        if not ok then chat('GPS: %s', tostring(err)) end
    end

    -- ---- search ----
    local p = state.pending
    if p then
        local deadline = now + Gps.FrameBudgetMs[0] / 1000.0
        local status = astarM.step(p.st, Gps.MaxExpandPerFrame[0], deadline)
        if status == 'done' then
            state.pending = nil
            finishSearch(p)
        elseif status == 'failed' then
            state.pending = nil
            if not p.isRecalc then chat('GPS: %s', tostring(p.st.err)) end
        elseif p.st.expanded > Gps.MaxExpandTotal[0] then
            state.pending = nil
            if not p.isRecalc then
                chat('GPS: gave up after %d nodes - try a closer destination.', p.st.expanded)
            end
        end
    end

    -- ---- live route ----
    local r = state.route
    if not r then return end

    local px, py, pz = playerPos()
    if not px then return end

    if dt > 0 then
        routeM.sampleSpeed(state.speed, playerSpeedMs(), dt)
    end

    local resnap = Gps.ResnapFrames[0]
    if resnap < 1 then resnap = 1 end
    if state.frame % resnap ~= 0 then return end

    local opts = routeM.optsFrom(Gps, r.weightMode)
    routeM.updateProgress(r, px, py, opts)

    if routeM.checkArrival(r, px, py, pz, opts) then
        if Gps.NotifyArrival[0] then
            chat('GPS: arrived at %s.', r.label or 'your destination')
        end
        fire(state.onArrival, M.getRoute())
        -- Drop the map waypoint too, but only when the route came from one.
        -- GTA-GPS-Redux does the same inside its removeRadius, and it is the
        -- behaviour that stops a stale marker sitting on the map after you
        -- have already got there.
        if Gps.ClearWaypointOnArrival[0] and r.fromWaypoint and not MOONDEV then
            pcall(removeWaypoint)
        end
        if Gps.ClearOnArrival[0] then M.clear() end
        return
    end

    if not state.pending and routeM.shouldRecalc(r, now, opts) then
        r.lastRecalc = now
        r.offSince = nil
        local ok = startSearch(r.dest.x, r.dest.y, r.dest.z, r.label, true, r.destZKnown)
        if ok then
            log('off route by %.0f units (threshold %.0f), recalculating',
                r.offDist, routeM.recalcThreshold(r, opts))
        end
    end
end

-- ---------------------------------------------------------------------------
-- Render entry points
-- ---------------------------------------------------------------------------

-- Called from fastmap.renderMap, inside the map clip rect.
function M.renderRouteLayer(drawList, scrollX, scrollY, windowPos, name)
    if not Gps or not Gps.Enable[0] then return end
    local r = state.route
    if not r then return end
    renderM.renderMapLayer(drawList, scrollX, scrollY, windowPos, name, r, Gps)
end

-- Called from the entry's onD3DPresent, next to hud.drawElements.
function M.drawWorld()
    if not Gps or not Gps.Enable[0] or not Gps.Draw3D[0] then return end
    local r = state.route
    if not r then return end
    local px, py, pz = playerPos()
    if not px then return end
    renderM.renderWorldRibbon(r, Gps, px, py, pz,
        routeM.recalcThreshold(r, routeM.optsFrom(Gps, r.weightMode)))
end


-- ---------------------------------------------------------------------------
-- Diagnostics
-- ---------------------------------------------------------------------------

function M.diagnose()
    local lines = nodesM.diagnose()
    if state.failed then
        lines[#lines + 1] = 'status: DISABLED - ' .. state.failed
    elseif state.building then
        lines[#lines + 1] = 'status: building the graph'
    elseif state.ready then
        local s = state.stats
        lines[#lines + 1] = string.format(
            'status: ready - %d vehicle nodes, %d links, %d navi, %d ped nodes, %d KB%s',
            s.vehNodes, s.vehLinks, s.navi, s.pedNodes, s.memKB,
            s.fromCache and ' (from cache)' or '')
    else
        lines[#lines + 1] = 'status: not started'
    end
    lines[#lines + 1] = string.format('destinations known: %d', poiM.count())
    do
        local g = state.graphs and state.graphs.veh
        local px, py, pz = playerPos()
        if g and px then
            local i, d = nodesM.findClosestNode(g, px, py, pz, Gps.SnapRadius[0], true,
                'deck', Gps.SnapZTolerance[0])
            if i >= 0 then
                lines[#lines + 1] = string.format(
                    'you are at %.0f, %.0f, %.1f - nearest road node %.0f away, %+.1f z%s',
                    px, py, pz, d, g.pz[i] - pz,
                    band(g.flags[i], 0x2000) ~= 0 and ' (highway)' or '')
            else
                lines[#lines + 1] = string.format(
                    'you are at %.0f, %.0f, %.1f - NO road node within %.0f units',
                    px, py, pz, Gps.SnapRadius[0])
            end
        end
    end
    local r = state.route
    if r then
        lines[#lines + 1] = string.format(
            'active route: %s, %d points, %.0f of %.0f units remaining, %.1f off line',
            r.label or '?', r.n, r.remaining, r.total, r.offDist)
    end
    return lines
end

-- ---------------------------------------------------------------------------
-- Lifecycle
-- ---------------------------------------------------------------------------

--[[
    init(core) - called once from the entry after the config tables exist.
    `core` supplies Paths so the cache and the POI file land next to the other
    autobind config.
]]
function M.init(core)
    paths.cache = core.Paths.settings .. 'gps_graph.bin'
    paths.poi   = core.Paths.settings .. 'gps_poi.json'

    if cfgM.migrate(Gps) then
        log('config migrated to schema %d', cfgM.SCHEMA_VERSION)
    end

    loadPoi()

    if Gps.Enable[0] and Gps.WarmOnStart[0] then
        M.start()
    end
    return M
end

--[[
    Kick off the loader. Safe to call repeatedly; it no-ops while a build is in
    flight or already done. The thread exits by falling off the end of
    loaderThread - never by terminating itself, which corrupts the scheduler.
]]
function M.start()
    if state.ready or state.building then return end
    state.failed = nil
    -- Claim the slot BEFORE the thread exists. lua_thread.create only queues
    -- the body, so a second start() in the same frame (init plus a /gpsrebuild,
    -- say) would otherwise spawn a second loader: two full parses racing each
    -- other and both writing the cache file.
    state.building = true
    lua_thread.create(function()
        local ok, err = pcall(loaderThread)
        if not ok then
            state.building = false
            state.failed = 'loader crashed: ' .. tostring(err)
            log(state.failed)
        end
    end)
end

-- Drop the graph and the cache and rebuild from the DAT files. Wired to
-- /gpsrebuild for when a path mesh has been swapped under a live install.
function M.rebuild()
    M.clear()
    state.ready = false
    state.graphs = nil
    os.remove(paths.cache)
    M.start()
end

M.paths = paths
M.poi = poiM
M.nodes = nodesM

return M
