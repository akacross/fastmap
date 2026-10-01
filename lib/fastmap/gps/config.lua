--[[
    autobind.gps.config - defaults, schema and migration for the GPS router.

    The entry script owns the `Gps` global the same way it owns `FastMap` /
    `Speedo` / `Gearbox`: it calls M.build() once, stores the result in the
    global, deep-copies it into DefaultGps, and core.loadAllConfigs merges
    config/autobind/gps.json over it. Everything in this module is therefore
    pure data plus the migration hook - it must not touch the game.

    Every field below is a tunable and every one is documented. Values are
    mimgui `new.*` cdata so the settings window can bind them directly, which
    is the same contract the other config tables use.

    ASSUMPTION: autobind's cjc config loader merges by key and leaves unknown
    keys alone, so adding a field here is backwards compatible with an older
    gps.json. Fields REMOVED from here are dropped on the next save.
]]

local imgui = require('akacross.mimgui')
local new = imgui.new

local M = { _VERSION = '0.1.2' }

-- Bumped whenever a field changes meaning (not when one is merely added).
-- M.migrate rewrites an older on-disk config to the current meaning.
M.SCHEMA_VERSION = 1

-- Binary graph cache format. Bumped when nodes.lua changes the layout it
-- writes; a mismatch makes the cache be discarded and rebuilt, never
-- reinterpreted.
--
-- 4 adds a checksum over the payload and a structural validation pass. Before
-- that the only integrity checks were on the SOURCE files (the fingerprint),
-- so a truncated or corrupted cache passed every test and was then trusted
-- absolutely - and its contents are used as array indices, which turns bad
-- bytes on disk into out-of-bounds writes into the Lua heap.
M.CACHE_VERSION = 4

function M.build()
    return {
        -- ---- lifecycle ------------------------------------------------
        Enable = new.bool(true),
        -- Parse/deserialise the graph at script load rather than on the first
        -- route request. This is what makes the waypoint hotkey feel instant;
        -- turning it off moves ~0.3-3s of work to the first route.
        WarmOnStart = new.bool(true),
        -- Read/write the binary graph cache next to the config. Disabling it
        -- forces a full NODES*.DAT parse every launch.
        UseCache = new.bool(true),
        -- Also build the ped graph, for on-foot routing. Costs about another
        -- 1.6 MB and ~40% more parse time; off by default because the driving
        -- graph is what the binds use.
        PedGraph = new.bool(false),
        -- Hard ceiling on how long the loader/search may work inside one
        -- frame. The spec budget is 4 ms; 3 ms leaves headroom for the rest
        -- of autobind's per-frame work.
        FrameBudgetMs = new.float[1](3.0),

        -- ---- routing cost model ---------------------------------------
        -- Base cost of a link is its true 3D length in world units. The
        -- game stores a rounded byte per link (CPathFind::m_pLinkLengths);
        -- switching this on uses that byte instead, which reproduces retail
        -- DoPathSearch ordering exactly but is coarser (it quantises to 1
        -- unit and bottoms out at 1, so links under a unit all cost the
        -- same). The heuristic is scaled to stay admissible either way.
        UseGameLinkLengths = new.bool(false),
        -- Multipliers applied to a link's cost from the TARGET node's flags.
        -- These are penalties, not exclusions: a route through a dead end is
        -- still found if it is the only one.
        CostDeadEnd = new.float[1](4.0),      -- CPathNode::m_onDeadEnd
        CostWater = new.float[1](12.0),       -- CPathNode::m_bWaterNode (boat lanes)
        CostRoadblock = new.float[1](3.0),    -- CPathNode::m_bRoadBlocks
        CostSwitchedOff = new.float[1](1.15), -- CPathNode::m_isSwitchedOff
        CostEmergency = new.float[1](2.5),    -- m_nBehaviourType == 1 (roadblock/emergency)
        -- Below 1.0 this attracts the search onto highways, mirroring the
        -- retail traffic bias. Applied only while the straight-line distance
        -- still to run exceeds HighwayBiasDistance, so short urban hops are
        -- not dragged onto a freeway.
        --
        -- Implemented internally as a penalty on ordinary roads rather than a
        -- discount on motorways - same preference, but every multiplier stays
        -- at or above 1.0 so the heuristic keeps full strength. Without that,
        -- 0.50 cost 40,637 expansions across four cross-map routes against
        -- 32,132 at 0.82; with it, 27,247 and 27,444 respectively, so the
        -- strength of the preference is now free either way.
        CostHighway = new.float[1](0.82),     -- CPathNode::m_bHighway
        HighwayBiasDistance = new.float[1](700.0),
        -- One-way streets. A segment carries a lane count per direction
        -- (CCarPathLink::m_numSameDirLanes / m_numOppositeDirLanes); zero lanes
        -- our way means the road is one-way against us. About 20% of segments
        -- are one-way somewhere. This is a penalty rather than a wall so a
        -- destination reachable only the wrong way up a side street still
        -- routes; raise it to make wrong-way legs effectively impossible.
        RespectOneWay = new.bool(true),
        CostWrongWay = new.float[1](25.0),
        -- Gradient. 99% of vehicle links in a stock install are under 20
        -- degrees and only 54 of 62,936 (0.086%) exceed 30 - the aqueduct
        -- banks, a few dirt climbs. The game files list them as vehicle paths
        -- and technically SA physics will drag a car up them, but a router
        -- that treats a 55-degree concrete bank as ordinary road sends you up
        -- a wall when a ramp exists fifty metres away.
        --
        -- Links steeper than SteepAngle cost this much more, scaled by how far
        -- past it they are. A penalty, not a wall: somewhere only reachable up
        -- a bank still routes.
        SteepAngle = new.float[1](25.0),
        CostSteep = new.float[1](14.0),
        -- Search limits. Expansions per frame keeps a cross-map search inside
        -- the frame budget; the total is the give-up point.
        MaxExpandPerFrame = new.int(3000),
        MaxExpandTotal = new.int(250000),
        -- How far a destination or the player may be from the nearest routable
        -- node before the request is rejected. Mirrors the maxDistance cutoff
        -- of CPathFind::FindNodeClosestToCoors.
        SnapRadius = new.float[1](200.0),
        -- Height tolerance when snapping YOU to a road, in world units. Roads
        -- in San Andreas stack: the elevated freeway past Idlewood sits ~14
        -- units over the street, and the sunken roads north of it ~10 under.
        -- Without this, standing under the freeway snapped to the freeway and
        -- the route began on a motorway with no ramp within reach. Nodes
        -- further than this in z are only considered when nothing on your own
        -- level is in range at all.
        --
        -- Big enough to cover a car's ride height and a road's camber, small
        -- enough to separate two decks. Raise it if you route from rooftops.
        SnapZTolerance = new.float[1](7.0),
        -- Take the way you are facing into account, so a route does not open
        -- with a U-turn when carrying on forward is about as good.
        --
        -- Two places use it: which node you snap to (mirroring
        -- CPathFind::FindNodeClosestToCoorsFavourDirection) and which way you
        -- leave it (a penalty on the first link only). The weight is in world
        -- units and retail's own constant is 20, giving a node or a first move
        -- directly behind you a handicap of 40 units - so it will still turn
        -- you round when going forward costs more than that.
        -- How many nearby nodes each end of the route may choose between.
        --
        -- A divided road is two node chains about 19 units apart (measured:
        -- median 19, p10 13, p90 32 on the highways), so committing to the
        -- single nearest node is a coin toss between carriageways - and the
        -- wrong one means driving past the destination and looping back to
        -- reach it. Over 120 sampled routes, 44 were longer than they needed
        -- to be for exactly that reason, by up to 2,181 units.
        --
        -- With a shortlist the search decides which one is actually cheap to
        -- reach. 1 restores the old single-node behaviour.
        SnapCandidates = new.int(6),
        HeadingBias = new.bool(true),
        HeadingWeight = new.float[1](20.0),

        -- ---- path post-processing -------------------------------------
        -- Drop a node when the turn through it is under this many degrees.
        -- 0 keeps every node.
        PruneAngleDeg = new.float[1](6.0),
        -- ...but keep it anyway if dropping it would move the drawn line more
        -- than this far vertically from the real road. A ramp climbs along a
        -- straight line in plan view, so the angle test alone deletes every
        -- node on it and leaves one chord from bottom to top - which in 3D
        -- goes through the embankment rather than up the ramp. That is what
        -- made a route out of the Los Santos aqueduct look like an instruction
        -- to drive up a wall. 0 disables the height test.
        PruneZTolerance = new.float[1](1.0),
        -- Offset each drawn segment onto the correct side of the road using
        -- the navi-link lane counts.
        LaneOffset = new.bool(true),
        -- World units per lane. CRoadBlocks::GetRoadBlockNodeInfo sizes a
        -- roadblock as (numLanes + 1) * 5.0, so a lane is 5 units.
        LaneWidth = new.float[1](5.0),
        -- +1 offsets to the right of travel (San Andreas drives on the right).
        -- -1 mirrors it, for a left-hand-traffic map mod. The magnitude comes
        -- from the TOTAL lane count so it does not depend on which way you are
        -- going; see the note in route.lua for why using only the oncoming
        -- count made motorways draw on the left.
        LaneSide = new.int(1),

        -- ---- recalculation --------------------------------------------
        -- Re-snap the player to the nearest route point every N frames.
        ResnapFrames = new.int(10),
        -- Distance from the route polyline that counts as having left it.
        CorridorWidth = new.float[1](30.0),
        -- Seconds a departure must persist before a recompute fires, and the
        -- minimum gap between two recomputes. Stops a lane change or an
        -- underpass from thrashing the search.
        RecalcDebounce = new.float[1](2.5),
        -- Arrival test radius, and whether to say so in chat.
        ArrivalRadius = new.float[1](20.0),
        NotifyArrival = new.bool(true),
        -- Auto-clear the route once arrival fires.
        ClearOnArrival = new.bool(true),
        -- Also remove the map waypoint on arrival, when the route came from
        -- one. GTA-GPS-Redux does this inside its removeRadius; without it a
        -- stale marker sits on the map after you have already got there.
        ClearWaypointOnArrival = new.bool(true),

        -- ---- travel mode ----------------------------------------------
        -- Adapt the routing rules to what you are travelling in, the way
        -- CPathFind::DoPathSearch's own arguments do:
        --   a boat routes on the water nodes (its `waterPath` flag),
        --   a bicycle or being on foot ignores one-way streets (GTA-GPS-Redux
        --     passes sameLaneOnly = false for VEHICLE_BMX, and a cyclist
        --     really is not held to the direction of traffic),
        --   everything else, motorbikes included, keeps normal road rules.
        -- Turn off to route as a car whatever you are in.
        AutoTravelMode = new.bool(true),

        -- ---- rendering ------------------------------------------------
        -- The route draws onto autobind's own map windows only. The stock GTA
        -- radar is deliberately not a target: enabling FastMap switches the
        -- game radar off (fastmap.radar stubs CHud::DrawRadar), which also freezes
        -- CRadar::vec2DRadarOrigin and m_radarRange - see the "two radar
        -- statics are a trap" section of docs/RADAR_MEMORY.md. MiniMap is the
        -- radar stand-in here and FastMap the pause-map stand-in, which is the
        -- same split fastmapIcons already uses.
        DrawMiniMap = new.bool(true),
        DrawFastMap = new.bool(true),
        -- 3D ribbon on the road ahead.
        Draw3D = new.bool(false),
        Draw3DSegments = new.int(14),         -- how many segments ahead
        Draw3DMaxDist = new.float[1](260.0),  -- and how far, world units
        Draw3DWidth = new.float[1](3.4),      -- screen px at 10 units away
        -- Destination marker on the map layers.
        DrawDestMarker = new.bool(true),

        RouteColor = imgui.ImVec4(0.16, 0.78, 1.00, 0.95),
        RouteOutlineColor = imgui.ImVec4(0.02, 0.06, 0.10, 0.85),
        -- 0 disables the outline pass (one less draw call per segment).
        OutlineWidth = new.float[1](1.6),
        MiniMapThickness = new.float[1](2.4),
        FastMapThickness = new.float[1](2.2),
        -- What happens to the part of the route already driven. The live leg is
        -- always cut at the player (at their projection onto the line, not at
        -- the vertex behind them), so this only decides whether the driven part
        -- is drawn faintly behind you or not drawn at all.
        --
        -- Off by default: a clean cut at the car is what reads as "you are
        -- here". Turn it on for a breadcrumb trail on a zoomed-out map.
        DimTravelled = new.bool(false),
        TravelledAlpha = new.float[1](0.28),

        -- ---- HUD ------------------------------------------------------
        Hud = new.bool(true),
        HudPivot = imgui.ImVec2(0.0, 0.0),
        HudScale = new.float[1](1.0),
        HudBackground = new.bool(true),
        HudBackgroundColor = imgui.ImVec4(0.03, 0.04, 0.06, 0.72),
        HudTextColor = imgui.ImVec4(1.0, 1.0, 1.0, 1.0),
        HudAccentColor = imgui.ImVec4(0.16, 0.78, 1.00, 1.0),
        HudShowNextTurn = new.bool(true),
        HudShowEta = new.bool(true),
        -- 0 = metric (m / km / km/h), 1 = imperial (ft / mi / mph).
        Units = new.int(0),
        -- ETA source. Measured uses a rolling average of the player's actual
        -- speed and falls back to AvgSpeed until enough samples exist.
        UseMeasuredSpeed = new.bool(true),
        AvgSpeed = new.float[1](60.0), -- km/h, used for ETA when measuring is off

        -- ---- destination resolution -----------------------------------
        -- Minimum fuzzy score (0..1) for a name match to be accepted, and the
        -- margin the best match must beat the runner-up by to be taken
        -- without showing a disambiguation list.
        MatchThreshold = new.float[1](0.42),
        MatchDecisiveMargin = new.float[1](0.12),
        MatchMaxResults = new.int(6),

        -- ---- persisted last destination -------------------------------
        -- Written by setDestination so /gpslast survives a reconnect.
        LastDest = new.float[3](0.0, 0.0, 0.0),
        LastLabel = new.char[64](""),
        LastValid = new.bool(false),
        -- Whether LastDest's z is a real height or a placeholder, so /gps last
        -- snaps the same way the original request did.
        LastZKnown = new.bool(false),

        -- ---- schema ---------------------------------------------------
        Version = new.int(M.SCHEMA_VERSION)
    }
end

--[[
    Rewrite an on-disk config that predates the current schema. Called by
    gps.init once, after core.loadAllConfigs has merged gps.json over the
    defaults, so `cfg` is the live global.

    Returns true when it changed something (the caller then saves).
]]
function M.migrate(cfg)
    if cfg == nil or cfg.Version == nil then
        return false
    end

    local from = cfg.Version[0]
    if from == M.SCHEMA_VERSION then
        return false
    end

    -- No breaking revisions exist yet. When one lands, add a branch here that
    -- converts `from` forward one step at a time, e.g.:
    --   if from < 2 then cfg.CorridorWidth[0] = cfg.CorridorWidth[0] * 0.5 end
    -- Fields added since `from` already hold their default, because the
    -- loader merged the older JSON over a freshly built table.

    cfg.Version[0] = M.SCHEMA_VERSION
    return true
end

return M
