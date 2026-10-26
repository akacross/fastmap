--[[
    fastmap.gps.route - a raw node path made drawable and trackable: the
    lane-offset polyline, cumulative distances, per-vertex turn angles,
    progress along the line, ETA, and the recalculation policy.

    San Andreas is X east, Y north, Z up: the right-hand perpendicular of a
    travel direction (dx, dy) is (dy, -dx), and lanes are offset that way
    (traffic drives on the right). A lane is 5.0 units
    (CRoadBlocks::GetRoadBlockNodeInfo: (numLanes + 1) * 5.0). Vertices
    carry the offset (the average of their two segments'), so the polyline
    stays connected at corners.
]]

local ffi = require('ffi')

local M = { _VERSION = '0.1.1' }

local sqrt, abs, atan2, deg, min, max = math.sqrt, math.abs, math.atan2, math.deg, math.min, math.max

-- A turn this sharp or sharper is worth announcing in the HUD.
local TURN_ANNOUNCE_DEG = 28.0
-- Do not announce a turn further ahead than this (world units).
local TURN_LOOKAHEAD = 400.0

-- ---------------------------------------------------------------------------
-- Construction
-- ---------------------------------------------------------------------------

-- build(g, nodeArr, count, linkArr, opts) -> route | nil, err. nodeArr/linkArr
-- are astar.reconstruct's; opts the resolved config numbers (M.optsFrom).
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
        Offset to the middle of our side from the TOTAL lane count, the same
        whichever way you travel:

            offset = ((opp + same) / 2 - 0.5) lanes

        A divided carriageway reports 2+0 one way and 0+2 the other, so the
        oncoming count alone swapped sides with direction. A two-way street
        (1+1) and both readings of a divided road give +2.5, a single lane 0.
        Gps.LaneSide flips it for left-hand traffic.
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
    -- Endpoints always survive; a vertex goes when the heading barely changes.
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

                -- A vertex also survives when dropping it would misstate the
                -- height: a ramp is straight in plan view, and pruning it to
                -- one chord would run through the embankment. Its z is compared
                -- with the interpolation between the last kept and the next
                -- vertex, at its own ground position.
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

    -- Signed: positive is a right turn (clockwise from above), as the lane
    -- offset's perpendicular.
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
        -- How far off the line the player was when the route was built
        -- (M.recalcThreshold measures from it); set after the first snap.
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
        -- Lane offsetting only for something that drives in a lane (not on
        -- foot or on a bicycle).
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

-- updateProgress(route, x, y, opts): snap the player onto the polyline; update
-- travelled/remaining/offDist and the cursor. A window around the cursor is
-- searched first (a route that doubles back has two segments metres from the
-- player); a full scan only when the window has nothing in the corridor.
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
        -- The global result only when it puts the player ON the route, not merely
        -- closer: near itself (a divided road, a cloverleaf) it would throw the
        -- cursor forward and collapse `remaining`.
        if fi >= 0 and fd2 <= corr2 and fd2 < d2 then d2, i, t = fd2, fi, ft end
    end
    if i < 0 then return end

    route.cursor = i
    route.offDist = sqrt(d2)
    local segLen = cum[i + 1] - cum[i]
    route.travelled = cum[i] + segLen * t
    route.remaining = max(0, route.total - route.travelled)

    -- Where the player sits ON the line: the renderers split here, not at the
    -- cursor vertex (a pruned straight is one long segment).
    local ax, ay, az = pts[i * 3], pts[i * 3 + 1], pts[i * 3 + 2]
    local bx, by, bz = pts[(i + 1) * 3], pts[(i + 1) * 3 + 1], pts[(i + 1) * 3 + 2]
    route.snapX = ax + (bx - ax) * t
    route.snapY = ay + (by - ay) * t
    route.snapZ = az + (bz - az) * t
end

-- Distance and direction of the next turn worth announcing, or nil:
-- { dist, angle, dir } with dir 'left' | 'right'.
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

-- Recalculation: true once per departure, after `debounce` seconds continuously
-- outside the corridor, and never two recomputes closer than that (a lane
-- change or an underpass is well under a second). The caller sets
-- route.lastRecalc = now when it acts.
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

-- How far off counts as off, for THIS route: a corridor's width beyond
-- baseOffDist, how far off the route began (a route starts at the nearest
-- node, maybe 63 units away; measured from zero, that would recalculate
-- forever while parked).
function M.recalcThreshold(route, opts)
    local base = route.baseOffDist or 0
    if base > opts.corridor then return base + opts.corridor end
    return opts.corridor
end

--[[
    Arrival, on either of two direct distance tests: near the requested
    destination, or near the polyline's last point (the route ends at the
    nearest ROAD node, often beyond the arrival radius from a click or a POI
    centroid). Never `remaining <= arrivalRadius`: a bad snap collapses
    `remaining` from anywhere. Vertical slack is generous (car parks,
    flyovers put the player 10+ units above the node).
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

-- Rolling speed estimate, world units per second (= m/s), sampled each tick.
-- The floor keeps a red light from sending the ETA to infinity; the EMA
-- (tau ~ 8 s) rides out a single stop.
local SPEED_FLOOR = 2.0   -- m/s, about 7 km/h
local SPEED_TAU   = 8.0
-- Below this the player counts as stopped and the sample is discarded: sitting
-- still is not a travelling speed.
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
