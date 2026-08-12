--[[
    autobind.gps.route - turns a raw node path into something drawable and
    trackable: lane-offset polyline, cumulative distances, per-vertex turn
    angles, progress along the line, ETA, and the recalculation policy.

    Geometry note. San Andreas is X east, Y north, Z up, so the right-hand
    perpendicular of a travel direction (dx, dy) is (dy, -dx). Lane offsetting
    pushes the drawn line that way, because the game drives on the right.

    How much: the navi node for a segment sits on the road centreline and
    carries a lane count for each direction. With `opp` lanes coming the other
    way and `same` lanes going ours, the cross-section left-to-right is
    [opp][same], the centreline is at (opp+same)/2 lanes from the left edge,
    and the middle of our block is at opp + same/2. The offset from the
    centreline is the difference, opp/2 lanes. A one-way street (opp = 0)
    therefore draws down the middle, which is correct.

    Lane width is 5.0 units, from CRoadBlocks::GetRoadBlockNodeInfo, which
    sizes a roadblock spanning the whole road as (numLanes + 1) * 5.0.

    Vertices, not segments, carry the offset. Offsetting each segment
    independently would tear the polyline apart at every corner; averaging the
    two adjacent segment offsets at each vertex keeps it connected and is
    indistinguishable at map scale.
]]

local ffi = require('ffi')

local M = { _VERSION = '0.1.0' }

local sqrt, abs, atan2, deg, min, max = math.sqrt, math.abs, math.atan2, math.deg, math.min, math.max

-- A turn this sharp or sharper is worth announcing in the HUD.
local TURN_ANNOUNCE_DEG = 28.0
-- Do not announce a turn further ahead than this (world units).
local TURN_LOOKAHEAD = 400.0

-- ---------------------------------------------------------------------------
-- Construction
-- ---------------------------------------------------------------------------

--[[
    build(g, nodeArr, count, linkArr, opts) -> route | nil, err

    nodeArr/linkArr are the arrays astar.reconstruct returns. opts carries the
    resolved config numbers (see M.optsFrom).
]]
function M.build(g, nodeArr, count, linkArr, opts)
    if not nodeArr or count < 2 then
        return nil, 'route needs at least two nodes'
    end
    opts = opts or M.optsFrom(nil)

    local px, py, pz = g.px, g.py, g.pz
    local linkNavi, naviAttach, naviOpp, naviSame = g.linkNavi, g.naviAttach, g.naviOpp, g.naviSame

    -- ---- 1. per-segment lane offset vectors -------------------------------
    -- segOff[i] is the offset of the segment from vertex i to vertex i+1.
    local segs = count - 1
    local segOffX = ffi.new('float[?]', segs > 0 and segs or 1)
    local segOffY = ffi.new('float[?]', segs > 0 and segs or 1)

    --[[
        Offset to the rightmost lane of our direction, using the TOTAL lane
        count across the segment.

        This used to use only the oncoming-lane count, on the reasoning that
        the node sits on the road's shared centreline so half the oncoming
        block is the distance to the middle of ours. That holds for an ordinary
        two-way street and falls apart on anything divided, because there the
        node sits on the CARRIAGEWAY centre and the lane counts are reported
        asymmetrically: measured over the graph, divided-highway segments
        appear as 2+0 one way and 0+2 the other, in exactly equal numbers
        (2,192 each). The old formula gave those +5.0 and 0.0 - so the line
        swapped sides with the direction of travel, which is why motorways
        looked left-hand while ordinary streets (an even 1+1, 37,828 of them)
        looked right.

        opp + same is the same number whichever way you travel, so the offset
        is now direction-independent and always to the right of travel:

            offset = ((opp + same) / 2 - 0.5) lanes

        Both readings of a divided carriageway now give +2.5, an ordinary
        two-way street stays at +2.5, and a single-lane road correctly gets 0.
        Flip Gps.LaneSide for a left-hand-traffic map.
    ]]
    if opts.laneOffset and naviOpp ~= nil then
        local laneUnit = opts.laneWidth * opts.laneSide
        for i = 0, segs - 1 do
            local u, v = nodeArr[i], nodeArr[i + 1]
            local li = linkArr[i + 1] -- the link taken INTO v, i.e. u -> v
            local lanesRight = 0
            if li >= 0 then
                local ni = linkNavi[li]
                if ni >= 0 then
                    local total = naviOpp[ni] + naviSame[ni]
                    lanesRight = total * 0.5 - 0.5
                    if lanesRight < 0 then lanesRight = 0 end
                end
            end
            if lanesRight > 0 then
                local dx, dy = px[v] - px[u], py[v] - py[u]
                local len = sqrt(dx * dx + dy * dy)
                if len > 0.001 then
                    local amount = lanesRight * laneUnit
                    -- right of travel = (dy, -dx)
                    segOffX[i] = dy / len * amount
                    segOffY[i] = -dx / len * amount
                end
            end
        end
    end

    -- ---- 2. vertex positions, offset by the mean of adjacent segments -----
    local rawX = ffi.new('float[?]', count)
    local rawY = ffi.new('float[?]', count)
    local rawZ = ffi.new('float[?]', count)
    for i = 0, count - 1 do
        local n = nodeArr[i]
        local ox, oy = 0, 0
        if i == 0 then
            ox, oy = segOffX[0], segOffY[0]
        elseif i == count - 1 then
            ox, oy = segOffX[segs - 1], segOffY[segs - 1]
        else
            ox = (segOffX[i - 1] + segOffX[i]) * 0.5
            oy = (segOffY[i - 1] + segOffY[i]) * 0.5
        end
        rawX[i] = px[n] + ox
        rawY[i] = py[n] + oy
        rawZ[i] = pz[n]
    end

    -- ---- 3. prune near-collinear vertices ---------------------------------
    -- Endpoints always survive. A vertex goes when the heading barely changes
    -- through it, which is most of them on a motorway and none of them in a
    -- junction.
    local keep = ffi.new('uint8_t[?]', count)
    keep[0] = 1
    keep[count - 1] = 1
    local epsDeg = opts.pruneAngleDeg
    local epsZ = opts.pruneZTolerance
    if epsDeg <= 0 then
        for i = 1, count - 2 do keep[i] = 1 end
    else
        local prev = 0
        for i = 1, count - 2 do
            local ax, ay = rawX[i] - rawX[prev], rawY[i] - rawY[prev]
            local bx, by = rawX[i + 1] - rawX[i], rawY[i + 1] - rawY[i]
            local la, lb = sqrt(ax * ax + ay * ay), sqrt(bx * bx + by * by)
            if la < 0.001 or lb < 0.001 then
                keep[i] = 0
            else
                local cross = ax * by - ay * bx
                local dot = ax * bx + ay * by
                local ang = abs(deg(atan2(cross, dot)))

                --[[
                    Height matters as much as heading, and leaving it out is
                    what made a route out of the Los Santos aqueduct look like
                    an instruction to drive up the embankment.

                    A ramp climbs steadily along a straight line in plan view,
                    so every one of its nodes is "collinear" and the 2D test
                    above deletes the lot - leaving a single chord from the
                    bottom of the ramp to the top, which in 3D passes straight
                    through the concrete. Measured on a real route out of the
                    aqueduct (z 2.2 to 22.8): the drawn line missed the actual
                    road by 5.2 units, 4.9 of it vertical.

                    So a vertex also survives when dropping it would
                    misrepresent the height: compare its z against the straight
                    interpolation between the last kept vertex and the next
                    one, at the position along the ground it actually sits.
                ]]
                local keepForZ = false
                if epsZ > 0 then
                    local spanX, spanY = rawX[i + 1] - rawX[prev], rawY[i + 1] - rawY[prev]
                    local span = sqrt(spanX * spanX + spanY * spanY)
                    if span > 0.001 then
                        local t = la / span
                        local zLine = rawZ[prev] + (rawZ[i + 1] - rawZ[prev]) * t
                        if abs(rawZ[i] - zLine) > epsZ then keepForZ = true end
                    end
                end

                if ang >= epsDeg or keepForZ then
                    keep[i] = 1
                    prev = i
                else
                    keep[i] = 0
                end
            end
        end
    end

    local n = 0
    for i = 0, count - 1 do if keep[i] == 1 then n = n + 1 end end
    if n < 2 then return nil, 'route collapsed to a single point' end

    local pts = ffi.new('float[?]', n * 3)
    local j = 0
    for i = 0, count - 1 do
        if keep[i] == 1 then
            pts[j * 3] = rawX[i]
            pts[j * 3 + 1] = rawY[i]
            pts[j * 3 + 2] = rawZ[i]
            j = j + 1
        end
    end

    -- ---- 4. cumulative distance and per-vertex turn angle ------------------
    local cum = ffi.new('float[?]', n)
    cum[0] = 0
    for i = 1, n - 1 do
        local dx = pts[i * 3] - pts[(i - 1) * 3]
        local dy = pts[i * 3 + 1] - pts[(i - 1) * 3 + 1]
        local dz = pts[i * 3 + 2] - pts[(i - 1) * 3 + 2]
        cum[i] = cum[i - 1] + sqrt(dx * dx + dy * dy + dz * dz)
    end

    -- Signed: positive is a right turn (clockwise from above), matching the
    -- perpendicular convention used for the lane offset.
    local turn = ffi.new('float[?]', n)
    for i = 1, n - 2 do
        local ax = pts[i * 3] - pts[(i - 1) * 3]
        local ay = pts[i * 3 + 1] - pts[(i - 1) * 3 + 1]
        local bx = pts[(i + 1) * 3] - pts[i * 3]
        local by = pts[(i + 1) * 3 + 1] - pts[i * 3 + 1]
        local cross = ax * by - ay * bx
        local dot = ax * bx + ay * by
        turn[i] = -deg(atan2(cross, dot))
    end

    return {
        n = n,
        pts = pts,
        cum = cum,
        turn = turn,
        total = cum[n - 1],
        -- progress
        cursor = 0,          -- index of the segment the player is on
        travelled = 0,
        remaining = cum[n - 1],
        offDist = 0,
        -- How far off the line the player was when this route was built. The
        -- recalculation corridor is measured from this, not from zero: see
        -- M.recalcThreshold. The controller fills it in after its first snap.
        baseOffDist = 0,
        offSince = nil,
        lastRecalc = 0,
        arrived = false,
        -- destination metadata, filled in by init
        dest = { x = pts[(n - 1) * 3], y = pts[(n - 1) * 3 + 1], z = pts[(n - 1) * 3 + 2] },
        label = nil,
        nodeCount = count
    }
end

-- Resolve the live config table into plain numbers once per build/update.
function M.optsFrom(cfg, mode)
    return {
        -- Lane offsetting only means something to something that drives in a
        -- lane. On foot or on a bicycle the line belongs on the path, not
        -- shifted half a carriageway to the right of it; the caller passes the
        -- travel mode through.
        laneOffset    = (cfg and cfg.LaneOffset[0] or false) and mode ~= 'free',
        laneWidth     = cfg and cfg.LaneWidth[0] or 5.0,
        laneSide      = cfg and cfg.LaneSide[0] or 1,
        pruneAngleDeg = cfg and cfg.PruneAngleDeg[0] or 6.0,
        pruneZTolerance = cfg and cfg.PruneZTolerance[0] or 1.0,
        corridor      = cfg and cfg.CorridorWidth[0] or 30.0,
        debounce      = cfg and cfg.RecalcDebounce[0] or 2.5,
        arrivalRadius = cfg and cfg.ArrivalRadius[0] or 20.0
    }
end

-- ---------------------------------------------------------------------------
-- Progress
-- ---------------------------------------------------------------------------

-- Squared distance from p to segment ab, plus the parameter t along it.
local function segDist2(pxv, pyv, ax, ay, bx, by)
    local abx, aby = bx - ax, by - ay
    local len2 = abx * abx + aby * aby
    local t = 0
    if len2 > 0.000001 then
        t = ((pxv - ax) * abx + (pyv - ay) * aby) / len2
        if t < 0 then t = 0 elseif t > 1 then t = 1 end
    end
    local cx, cy = ax + abx * t, ay + aby * t
    local dx, dy = pxv - cx, pyv - cy
    return dx * dx + dy * dy, t
end

--[[
    updateProgress(route, x, y, opts)

    Snaps the player onto the polyline, updates travelled/remaining/offDist and
    the cursor. Searches a window around the current cursor first, because a
    route that doubles back (a U-turn, a cloverleaf, a road running under
    itself) has two segments within metres of the player and the nearer one in
    absolute terms is often the wrong one. Only when the window has nothing
    inside the corridor does it fall back to a full scan.
]]
function M.updateProgress(route, x, y, opts)
    local n = route.n
    if n < 2 then return end
    local pts, cum = route.pts, route.cum

    local function scan(from, to)
        local bestD2, bestI, bestT = math.huge, -1, 0
        if from < 0 then from = 0 end
        if to > n - 2 then to = n - 2 end
        for i = from, to do
            local d2, t = segDist2(x, y,
                pts[i * 3], pts[i * 3 + 1],
                pts[(i + 1) * 3], pts[(i + 1) * 3 + 1])
            if d2 < bestD2 then bestD2, bestI, bestT = d2, i, t end
        end
        return bestD2, bestI, bestT
    end

    local corridor = opts.corridor
    local corr2 = corridor * corridor
    local d2, i, t = scan(route.cursor - 3, route.cursor + 40)
    if i < 0 or d2 > corr2 then
        local fd2, fi, ft = scan(0, n - 2)
        -- Adopt the global result ONLY when it actually puts the player on the
        -- route. Taking it merely because it is closer is what let a route that
        -- passes near itself - the two carriageways of a divided road, a
        -- cloverleaf, a road running under itself - throw the cursor forward
        -- onto a much later segment. That collapses `remaining` to nearly
        -- nothing, which used to read as an arrival and silently delete the
        -- route instead of recalculating.
        if fi >= 0 and fd2 <= corr2 and fd2 < d2 then d2, i, t = fd2, fi, ft end
    end
    if i < 0 then return end

    route.cursor = i
    route.offDist = sqrt(d2)
    local segLen = cum[i + 1] - cum[i]
    route.travelled = cum[i] + segLen * t
    route.remaining = max(0, route.total - route.travelled)

    -- Where the player actually sits ON the line. The renderers split the
    -- polyline here rather than at vertex `cursor`: after collinear pruning a
    -- straight run is a single segment hundreds of units long, so starting the
    -- live leg at its first vertex leaves the whole stretch you have already
    -- driven still drawn ahead of you.
    local ax, ay, az = pts[i * 3], pts[i * 3 + 1], pts[i * 3 + 2]
    local bx, by, bz = pts[(i + 1) * 3], pts[(i + 1) * 3 + 1], pts[(i + 1) * 3 + 2]
    route.snapX = ax + (bx - ax) * t
    route.snapY = ay + (by - ay) * t
    route.snapZ = az + (bz - az) * t
end

--[[
    Distance and direction of the next turn worth announcing, or nil.
    Returns { dist, angle, dir } with dir 'left' | 'right'.
]]
function M.nextTurn(route)
    local n = route.n
    local pts, cum, turn = route.pts, route.cum, route.turn
    local from = route.travelled
    for i = route.cursor + 1, n - 2 do
        local d = cum[i] - from
        if d > TURN_LOOKAHEAD then return nil end
        if d >= 0 and abs(turn[i]) >= TURN_ANNOUNCE_DEG then
            return {
                dist = d,
                angle = turn[i],
                dir = turn[i] > 0 and 'right' or 'left'
            }
        end
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- Policy
-- ---------------------------------------------------------------------------

--[[
    Recalculation policy. Returns true exactly once per departure: the player
    has to be outside the corridor continuously for `debounce` seconds, and two
    recomputes can never land closer together than that either. A lane change,
    an overtake or driving under a bridge all put the player outside the
    corridor for well under a second, which is the whole point of the timer.

    The caller sets route.lastRecalc = now when it acts on this.
]]
function M.shouldRecalc(route, now, opts)
    if route.arrived then return false end
    if route.offDist <= M.recalcThreshold(route, opts) then
        route.offSince = nil
        return false
    end
    if not route.offSince then
        route.offSince = now
        return false
    end
    if now - route.offSince < opts.debounce then return false end
    if now - route.lastRecalc < opts.debounce then return false end
    return true
end

--[[
    How far off the line counts as off it, for THIS route.

    Not simply `corridor`. A route can only ever start at the nearest node to
    you, so if the nearest road is 63 units away the route begins 63 units away
    and there is nothing any recalculation can do about it. Measuring against a
    flat corridor, that reads as permanently off route: it recalculates, gets
    the same 63 units back, waits out the debounce and recalculates again,
    forever, while parked. Seen in a live capture - "off route by 63 units,
    recalculating" then four seconds later "off route by 64 units,
    recalculating", with the car stationary on a verge beside the aqueduct.

    So the corridor is measured from whatever the route actually achieved:
    baseOffDist is how far off the line you were when it was built (set by the
    controller right after the first snap). Being no worse than that means the
    route is as good as one can be, and there is nothing to recompute. Getting
    a corridor's width worse than that is a real departure.
]]
function M.recalcThreshold(route, opts)
    local base = route.baseOffDist or 0
    if base > opts.corridor then return base + opts.corridor end
    return opts.corridor
end

--[[
    Arrival, on either of two tests, and BOTH are direct distance checks.

    The obvious one is proximity to the requested destination. On its own it is
    not enough: the destination is wherever the player pointed - a map click, a
    POI centroid, a player's blip - while the route ends at the nearest ROAD
    node to it. Those are routinely further apart than the arrival radius (a POI
    in the middle of a block, a waypoint dropped on a building), and a route
    that could be driven to its end without ever arriving would never clear
    itself and would keep asking to recalculate.

    So the second test is proximity to the last point of the polyline.

    What it is deliberately NOT is `remaining <= arrivalRadius`. `remaining` is
    derived from the snap in updateProgress, and a bad snap - the route passing
    near itself, a teleport, a respawn - collapses it to nearly zero from
    anywhere on the map. That made the route vanish with no arrival in sight and
    no recalculation, because arrival is tested before the recalculation policy.
    Distance to a fixed point cannot be faked that way.

    Vertical slack is generous on purpose: a multi-storey car park or a flyover
    puts the player 10+ units above the node they were routed to.
]]
local ARRIVAL_Z_SLACK = 30

function M.checkArrival(route, x, y, z, opts)
    if route.arrived then return false end
    local r2 = opts.arrivalRadius * opts.arrivalRadius

    local d = route.dest
    local dx, dy = x - d.x, y - d.y
    local dz = (z and (z - d.z)) or 0
    if dx * dx + dy * dy <= r2 and abs(dz) < ARRIVAL_Z_SLACK then
        route.arrived = true
        return true
    end

    local n = route.n
    local ex, ey, ez = route.pts[(n - 1) * 3], route.pts[(n - 1) * 3 + 1], route.pts[(n - 1) * 3 + 2]
    local ddx, ddy = x - ex, y - ey
    local ddz = (z and (z - ez)) or 0
    if ddx * ddx + ddy * ddy <= r2 and abs(ddz) < ARRIVAL_Z_SLACK then
        route.arrived = true
        return true
    end

    return false
end

-- ---------------------------------------------------------------------------
-- ETA
-- ---------------------------------------------------------------------------

--[[
    Rolling speed estimate, in world units per second (which is metres per
    second in San Andreas). Sampled by init each tick.

    The floor stops a red light from pushing the ETA to infinity, and the EMA
    is slow enough (tau ~ 8 s) that a single stop does not swing it.
]]
local SPEED_FLOOR = 2.0   -- m/s, about 7 km/h
local SPEED_TAU   = 8.0
-- Below this the player counts as stopped and the sample is discarded rather
-- than averaged in. Sitting still is not a travelling speed, and folding it in
-- is what produced a live capture reading "152 m, 1m 12s" while parked: the
-- average had decayed to the floor, so a two-minute walk's worth of ETA was
-- being quoted for a 150 m hop. Lights, traffic and handbrake turns all park
-- you for seconds at a time; none of them say anything about how fast you get
-- anywhere.
local SPEED_MOVING = 1.5  -- m/s, about 5 km/h

function M.newSpeedTracker()
    return { ema = 0, samples = 0, last = nil }
end

function M.sampleSpeed(tracker, speedMs, dt)
    if not speedMs or speedMs < 0 then return end
    if dt <= 0 then return end
    if speedMs < SPEED_MOVING then return end
    local alpha = 1.0 - math.exp(-dt / SPEED_TAU)
    if tracker.samples == 0 then
        tracker.ema = speedMs
    else
        tracker.ema = tracker.ema + (speedMs - tracker.ema) * alpha
    end
    tracker.samples = tracker.samples + 1
end

-- Seconds, or nil when there is nothing sensible to say.
function M.eta(route, tracker, cfg)
    local speed
    if cfg and cfg.UseMeasuredSpeed[0] and tracker and tracker.samples > 30 then
        speed = max(tracker.ema, SPEED_FLOOR)
    else
        local kmh = (cfg and cfg.AvgSpeed[0]) or 60.0
        speed = max(kmh / 3.6, SPEED_FLOOR)
    end
    if speed <= 0 then return nil end
    return route.remaining / speed
end

-- ---------------------------------------------------------------------------
-- Formatting helpers, shared by the HUD and the chat replies
-- ---------------------------------------------------------------------------

function M.formatDistance(units, imperial)
    if imperial then
        local feet = units * 3.28084
        if feet < 1000 then return string.format('%d ft', feet) end
        return string.format('%.1f mi', feet / 5280)
    end
    if units < 1000 then return string.format('%d m', units) end
    return string.format('%.1f km', units / 1000)
end

function M.formatEta(seconds)
    if not seconds then return '--' end
    if seconds < 60 then return string.format('%ds', seconds) end
    local m = math.floor(seconds / 60)
    if m < 60 then return string.format('%dm %02ds', m, seconds % 60) end
    return string.format('%dh %02dm', math.floor(m / 60), m % 60)
end

function M.pointAt(route, i)
    local p = route.pts
    return p[i * 3], p[i * 3 + 1], p[i * 3 + 2]
end

return M
