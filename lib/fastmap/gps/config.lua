--[[
    fastmap.gps.config - defaults, schema and migration for the GPS router.
    The entry stores M.build() in the `Gps` global and the config set merges
    gps.json over it. Pure data plus the migration hook; nothing touches the
    game. Values are mimgui `new.*` cdata, so the settings bind them
    directly. cjc merges by key: an added field is backwards compatible; a
    removed one drops on the next save.
]]

local imgui = require('akacross.mimgui')
local new = imgui.new

local M = { _VERSION = '0.1.4' }

-- Bumped when a field changes meaning (not when one is added); M.migrate
-- rewrites an older config.
M.SCHEMA_VERSION = 1

-- Binary graph cache format: bumped with nodes.lua's layout, and a mismatch
-- rebuilds, never reinterprets. 4: the payload checksum and structural
-- validation.
M.CACHE_VERSION = 4

function M.build()
    return {
        -- ---- lifecycle ------------------------------------------------
        Enable = new.bool(true),
        -- Load the graph at script load, not on the first request (the
        -- waypoint key feels instant; off moves ~0.3-3 s to the first route).
        WarmOnStart = new.bool(true),
        -- The binary graph cache; off parses NODES*.DAT every launch.
        UseCache = new.bool(true),
        -- Also build the ped graph (on-foot routing): ~1.6 MB more and ~40% more
        -- parse time.
        PedGraph = new.bool(false),
        -- Hard ceiling for the loader/search per frame (3 ms of the 4 ms budget).
        FrameBudgetMs = new.float[1](3.0),

        -- ---- routing cost model ---------------------------------------
        -- A link's base cost is its true 3D length. On: the game's rounded byte
        -- (CPathFind::m_pLinkLengths) - retail DoPathSearch ordering, but coarse
        -- (1-unit steps, floor 1). The heuristic stays admissible either way.
        UseGameLinkLengths = new.bool(false),
        -- Multipliers from the TARGET node's flags: penalties, not exclusions.
        CostDeadEnd = new.float[1](4.0),      -- CPathNode::m_onDeadEnd
        CostWater = new.float[1](12.0),       -- CPathNode::m_bWaterNode (boat lanes)
        CostRoadblock = new.float[1](3.0),    -- CPathNode::m_bRoadBlocks
        CostSwitchedOff = new.float[1](1.15), -- CPathNode::m_isSwitchedOff
        CostEmergency = new.float[1](2.5),    -- m_nBehaviourType == 1 (roadblock/emergency)
        -- Below 1.0 attracts the search onto highways (the retail traffic
        -- bias), only while the straight-line distance left exceeds
        -- HighwayBiasDistance. Applied as a penalty on ordinary roads, so the
        -- heuristic keeps full strength (astar.weightsFrom).
        CostHighway = new.float[1](0.82),     -- CPathNode::m_bHighway
        HighwayBiasDistance = new.float[1](700.0),
        -- One-way streets (zero lanes our way: CCarPathLink::m_numSameDirLanes /
        -- m_numOppositeDirLanes; ~20% of segments). A penalty, not a wall: a
        -- destination reachable only the wrong way still routes.
        RespectOneWay = new.bool(true),
        CostWrongWay = new.float[1](25.0),
        -- Gradient: only 54 of 62,936 vehicle links (0.086%) exceed 30 degrees
        -- (the aqueduct banks, dirt climbs). Links steeper than SteepAngle cost
        -- more the further past it they are - a penalty, not a wall.
        SteepAngle = new.float[1](25.0),
        CostSteep = new.float[1](14.0),
        -- Search limits: expansions per frame (the frame budget), and the total
        -- (the give-up point).
        MaxExpandPerFrame = new.int(3000),
        MaxExpandTotal = new.int(250000),
        -- How far the player or a destination may be from a routable node
        -- (CPathFind::FindNodeClosestToCoors' maxDistance).
        SnapRadius = new.float[1](200.0),
        -- Height tolerance when snapping YOU to a road: San Andreas stacks roads
        -- (the Idlewood freeway ~14 units over the street, sunken roads ~10
        -- under). Further nodes count only with nothing on your level in range.
        -- Covers ride height and camber, separates decks; raise it for rooftops.
        SnapZTolerance = new.float[1](7.0),
        -- The way you face counts, so a route does not open with a U-turn: in
        -- the snap (CPathFind::FindNodeClosestToCoorsFavourDirection) and on the
        -- first link. Weight in world units; retail's 20 gives a node or move
        -- straight behind you a 40-unit handicap.
        -- How many nearby nodes each end may choose between: a divided road is
        -- two chains ~19 units apart, and the nearest alone made 44 of 120
        -- routes longer, by up to 2,181 units. 1 = the nearest only.
        SnapCandidates = new.int(5),
        HeadingBias = new.bool(true),
        HeadingWeight = new.float[1](20.0),

        -- ---- path post-processing -------------------------------------
        -- Drop a node when the turn through it is under this many degrees; 0
        -- keeps every node.
        PruneAngleDeg = new.float[1](6.0),
        -- ...unless dropping it moves the drawn line more than this far
        -- vertically from the road (a ramp is straight in plan view). 0 disables
        -- the height test.
        PruneZTolerance = new.float[1](1.0),
        -- Offset each drawn segment onto its side of the road (navi lane counts).
        LaneOffset = new.bool(true),
        -- World units per lane (CRoadBlocks::GetRoadBlockNodeInfo: (numLanes + 1)
        -- * 5.0).
        LaneWidth = new.float[1](5.0),
        -- +1 offsets right of travel (San Andreas drives on the right); -1 for a
        -- left-hand-traffic map. The magnitude comes from the total lane count
        -- (route.lua).
        LaneSide = new.int(1),

        -- ---- recalculation --------------------------------------------
        -- Re-snap the player to the nearest route point every N frames.
        ResnapFrames = new.int(10),
        -- Distance from the route polyline that counts as having left it.
        CorridorWidth = new.float[1](30.0),
        -- Seconds a departure must last before a recompute, and the minimum gap
        -- between two (a lane change or an underpass must not thrash it).
        RecalcDebounce = new.float[1](2.5),
        -- Arrival test radius, and whether to say so in chat.
        ArrivalRadius = new.float[1](20.0),
        NotifyArrival = new.bool(true),
        -- Auto-clear the route once arrival fires.
        ClearOnArrival = new.bool(true),
        -- Also remove the map waypoint on arrival when the route came from one
        -- (GTA-GPS-Redux's removeRadius).
        ClearWaypointOnArrival = new.bool(true),

        -- ---- travel mode ----------------------------------------------
        -- Routing rules follow what you travel in, as CPathFind::DoPathSearch's
        -- arguments do: a boat on the water nodes (`waterPath`), a bicycle or on
        -- foot ignoring one-way streets, everything else (motorbikes included)
        -- normal road rules. Off routes as a car whatever you are in.
        AutoTravelMode = new.bool(true),

        -- ---- rendering ------------------------------------------------
        -- The route draws onto the mod's own map windows only, never the game
        -- radar (FastMap stubs CHud::DrawRadar, freezing vec2DRadarOrigin and
        -- m_radarRange: docs/RADAR_MEMORY.md). MiniMap stands in for the radar,
        -- FastMap for the pause map.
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
        -- The driven part of the route: drawn faintly behind you, or not at all.
        -- The live leg is always cut at your projection onto the line. Off by
        -- default (a clean cut reads as "you are here").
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
        -- ETA: a rolling average of your actual speed, AvgSpeed until there are
        -- enough samples.
        UseMeasuredSpeed = new.bool(true),
        AvgSpeed = new.float[1](60.0), -- km/h, used for ETA when measuring is off

        -- ---- destination resolution -----------------------------------
        -- Minimum fuzzy score (0..1) for a name match, and the margin the best
        -- must beat the runner-up by to skip the shortlist.
        MatchThreshold = new.float[1](0.42),
        MatchDecisiveMargin = new.float[1](0.12),
        MatchMaxResults = new.int(6),

        -- ---- persisted last destination -------------------------------
        -- Written by setDestination, so /fgps last survives a reconnect.
        LastDest = new.float[3](0.0, 0.0, 0.0),
        LastLabel = new.char[64](""),
        LastValid = new.bool(false),
        -- Whether LastDest's z is a real height, so /fgps last snaps as the
        -- original request did.
        LastZKnown = new.bool(false),

        -- ---- schema ---------------------------------------------------
        Version = new.int(M.SCHEMA_VERSION)
    }
end

-- Rewrite a config that predates the current schema. Called once by gps.init
-- after the merge (`cfg` is the live global). -> true when it changed something.
function M.migrate(cfg)
    if cfg == nil or cfg.Version == nil then
        return false
    end

    local from = cfg.Version[0]
    if from == M.SCHEMA_VERSION then
        return false
    end

    -- No breaking revisions yet. A new one converts `from` forward a step at a
    -- time, e.g.:
    --   if from < 2 then cfg.CorridorWidth[0] = cfg.CorridorWidth[0] * 0.5 end
    -- Added fields already hold their defaults.

    cfg.Version[0] = M.SCHEMA_VERSION
    return true
end

return M
