--[[
    fastmap.gps.astar - incremental A* over the CSR node graph. begin() builds
    a state, step() spends a bounded number of expansions (or a wall-clock
    budget) and returns 'running' until done; nothing is allocated per step.

    Against retail CPathFind::DoPathSearch (0x4515D0): the same flood-fill
    reachability gate and edge set; the cost is the true 3D link length
    rather than m_pLinkLengths' rounded byte (a rounded copy of it:
    distance/byte is 1.0 at p1, 1.05 at the median over 143,622 links) -
    Gps.UseGameLinkLengths uses the byte. The flag weights are ours.

    Admissibility: weights above 1.0 only make edges dearer. The game
    link-length byte (as low as half the true distance) can make one
    cheaper; hScale folds that in, so A* still returns the optimum.
]]

local ffi = require('ffi')
-- `bit` is a MoonLoader global; plain LuaJIT (the host tests) requires it.
local bit = rawget(_G, 'bit') or require('bit')

local M = { _VERSION = '0.1.1' }

local band, rshift = bit.band, bit.rshift
local sqrt, min, floor = math.sqrt, math.min, math.floor

local nodesM = require('fastmap.gps.nodes')
local FLAG_DEAD_END     = nodesM.FLAG_DEAD_END
local FLAG_SWITCHED_OFF = nodesM.FLAG_SWITCHED_OFF
local FLAG_ROADBLOCK    = nodesM.FLAG_ROADBLOCK
local FLAG_WATER        = nodesM.FLAG_WATER
local FLAG_HIGHWAY      = nodesM.FLAG_HIGHWAY

-- Worst true-distance / link-byte ratio in a stock install is 2.0; 0.45 leaves
-- margin for a modded mesh.
local GAME_LENGTH_H_SCALE = 0.45

local STATE_OPEN, STATE_CLOSED = 1, 2

-- ---------------------------------------------------------------------------
-- Per-graph scratch, reused for every search; `visit` plus a generation
-- counter replaces clearing 30k entries per run.
-- ---------------------------------------------------------------------------
local scratchCache = setmetatable({}, { __mode = 'k' })

local function getScratch(g)
    local s = scratchCache[g]
    if s and s.count == g.count then return s end
    local n = g.count > 0 and g.count or 1
    s = {
        count = g.count,
        gen = 0,
        visit    = ffi.new('uint32_t[?]', n),
        gScore   = ffi.new('float[?]', n),
        cameFrom = ffi.new('int32_t[?]', n),
        cameLink = ffi.new('int32_t[?]', n),
        state    = ffi.new('uint8_t[?]', n),
        goalMark = ffi.new('uint32_t[?]', n),
        heapCap  = 0,
        heapNode = nil,
        heapF    = nil,
        heapLen  = 0
    }
    scratchCache[g] = s
    return s
end

local function heapReserve(s, want)
    if s.heapCap >= want then return end
    local cap = s.heapCap > 0 and s.heapCap or 1024
    while cap < want do cap = cap * 2 end
    local node = ffi.new('int32_t[?]', cap)
    local f = ffi.new('float[?]', cap)
    if s.heapLen > 0 then
        ffi.copy(node, s.heapNode, s.heapLen * 4)
        ffi.copy(f, s.heapF, s.heapLen * 4)
    end
    s.heapNode, s.heapF, s.heapCap = node, f, cap
end

local function heapPush(s, node, f)
    heapReserve(s, s.heapLen + 1)
    local hn, hf = s.heapNode, s.heapF
    local i = s.heapLen
    s.heapLen = i + 1
    while i > 0 do
        local parent = rshift(i - 1, 1)
        if hf[parent] <= f then break end
        hn[i], hf[i] = hn[parent], hf[parent]
        i = parent
    end
    hn[i], hf[i] = node, f
end

local function heapPop(s)
    local len = s.heapLen
    if len == 0 then return -1, 0 end
    local hn, hf = s.heapNode, s.heapF
    local outNode, outF = hn[0], hf[0]
    len = len - 1
    s.heapLen = len
    if len > 0 then
        local node, f = hn[len], hf[len]
        local i = 0
        while true do
            local l = i * 2 + 1
            if l >= len then break end
            local r = l + 1
            local c = (r < len and hf[r] < hf[l]) and r or l
            if hf[c] >= f then break end
            hn[i], hf[i] = hn[c], hf[c]
            i = c
        end
        hn[i], hf[i] = node, f
    end
    return outNode, outF
end

-- ---------------------------------------------------------------------------
-- Weights
-- ---------------------------------------------------------------------------

--[[
    The live Gps config as plain numbers, once per search (no cdata index in
    the inner loop). `mode`:

      'road'  - the default.
      'water' - a boat: the water penalty inverts (DoPathSearch's `waterPath`
                swaps onto water nodes), so dry land costs.
      'free'  - a bicycle or on foot: one-way rules off (GTA-GPS-Redux,
                sameLaneOnly=false for VEHICLE_BMX).
]]
function M.weightsFrom(cfg, mode)
    local w = {
        deadEnd     = cfg and cfg.CostDeadEnd[0] or 4.0,
        water       = cfg and cfg.CostWater[0] or 12.0,
        roadblock   = cfg and cfg.CostRoadblock[0] or 3.0,
        switchedOff = cfg and cfg.CostSwitchedOff[0] or 1.15,
        emergency   = cfg and cfg.CostEmergency[0] or 2.5,
        highway     = cfg and cfg.CostHighway[0] or 0.82,
        highwayFrom = cfg and cfg.HighwayBiasDistance[0] or 700.0,
        wrongWay    = cfg and cfg.CostWrongWay[0] or 25.0,
        headingWeight = cfg and cfg.HeadingWeight[0] or 20.0,
        steepAngle  = cfg and cfg.SteepAngle[0] or 25.0,
        steep       = cfg and cfg.CostSteep[0] or 14.0,
        oneWay      = cfg and cfg.RespectOneWay[0] or false,
        useRaw      = cfg and cfg.UseGameLinkLengths[0] or false,
        waterMode   = mode == 'water'
    }
    if mode == 'water' then
        -- Boat lanes cheap, roads dear; no highway bias on water.
        w.landPenalty = w.water
        w.water = 1.0
        w.highway = 1.0
    elseif mode == 'free' then
        w.oneWay = false
    end

    -- The highway bias is a PENALTY ON ORDINARY ROADS, not a motorway discount:
    -- the same preference, but every multiplier stays >= 1.0, so the heuristic
    -- keeps full strength (a 0.5 discount took expansions from 24,781 to 40,637).
    if w.highway > 0 and w.highway < 1.0 then
        w.nonHighway = 1.0 / w.highway
    else
        w.nonHighway = 1.0
    end
    w.highway = 1.0

    w.hScale = 1.0
    if w.useRaw then w.hScale = GAME_LENGTH_H_SCALE end
    return w
end

-- ---------------------------------------------------------------------------
-- Search
-- ---------------------------------------------------------------------------

--[[
    begin(g, startIdx, goalIdx, weights) -> state | nil, err
    Fails before any expansion when the nodes are in different flood-fill
    groups (DoPathSearch's cheap reachability test). headingX/headingY, the
    unit vector the player faces, handicap the FIRST link out of the start by
    (1 - dot) * weight (retail's node scoring), additive and never negative.
]]
function M.begin(g, startArg, goalArg, weights, headingX, headingY, destPoint, srcPoint)
    if not g or g.count == 0 then return nil, 'graph not loaded' end

    -- Either end takes a node or a shortlist (a divided road's carriageways are
    -- ~19 units apart); the search picks the cheap one.
    local starts = type(startArg) == 'table' and startArg or { startArg }
    local goals  = type(goalArg)  == 'table' and goalArg  or { goalArg }
    if #starts == 0 then return nil, 'no start node' end
    if #goals == 0 then return nil, 'no destination node' end

    for _, i in ipairs(starts) do
        if i < 0 or i >= g.count then return nil, 'start node out of range' end
    end
    for _, i in ipairs(goals) do
        if i < 0 or i >= g.count then return nil, 'destination node out of range' end
    end

    -- Reachability per end, each filtered on its own (one nested loop with a
    -- break would keep only one goal).
    local liveStarts, liveGoals = {}, {}
    for _, si in ipairs(starts) do
        for _, gi in ipairs(goals) do
            if g.flood[si] == g.flood[gi] then liveStarts[#liveStarts + 1] = si break end
        end
    end
    for _, gi in ipairs(goals) do
        for _, si in ipairs(starts) do
            if g.flood[si] == g.flood[gi] then liveGoals[#liveGoals + 1] = gi break end
        end
    end
    if #liveStarts == 0 or #liveGoals == 0 then
        return nil, 'unreachable: the destination is not connected to your road network '
            .. '(flood-fill group ' .. tostring(g.flood[goals[1]]) .. ' vs yours '
            .. tostring(g.flood[starts[1]]) .. ')'
    end

    local s = getScratch(g)
    s.gen = s.gen + 1
    if s.gen == 0 then -- wrapped; force a real clear
        ffi.fill(s.visit, ffi.sizeof(s.visit))
        ffi.fill(s.goalMark, ffi.sizeof(s.goalMark))
        s.gen = 1
    end
    s.heapLen = 0

    -- The heuristic aims at the destination POINT: minus the furthest goal's
    -- offset it stays admissible (cost to the nearest goal G >= dist(v, point)
    -- - dist(point, G)).
    local dx0, dy0, dz0
    if destPoint then
        dx0, dy0, dz0 = destPoint[1], destPoint[2], destPoint[3] or 0
    else
        dx0, dy0, dz0 = g.px[liveGoals[1]], g.py[liveGoals[1]], g.pz[liveGoals[1]]
    end
    local goalSlack = 0
    for _, gi in ipairs(liveGoals) do
        s.goalMark[gi] = s.gen
        local ddx, ddy = g.px[gi] - dx0, g.py[gi] - dy0
        local d = sqrt(ddx * ddx + ddy * ddy)
        if d > goalSlack then goalSlack = d end
    end

    local st = {
        g = g,
        s = s,
        gen = s.gen,
        start = liveStarts[1],
        goal = liveGoals[1],
        starts = liveStarts,
        goals = liveGoals,
        w = weights or M.weightsFrom(nil),
        expanded = 0,
        slices = 0,
        chunk = 256,
        status = 'running',
        err = nil,
        gx = dx0, gy = dy0, gz = dz0,
        goalSlack = goalSlack,
        hx = headingX, hy = headingY
    }
    if st.hx then
        local hl = sqrt(st.hx * st.hx + st.hy * st.hy)
        if hl < 0.001 then st.hx, st.hy = nil, nil
        else st.hx, st.hy = st.hx / hl, st.hy / hl end
    end

    local hScale = st.w.hScale
    for _, si in ipairs(liveStarts) do
        -- Seed cost: reaching that node from where the player is.
        local seed = 0
        if srcPoint then
            local sdx, sdy = g.px[si] - srcPoint[1], g.py[si] - srcPoint[2]
            seed = sqrt(sdx * sdx + sdy * sdy)
            if st.hx then
                local sl = sqrt(sdx * sdx + sdy * sdy)
                if sl > 0.001 then
                    local dot = (sdx * st.hx + sdy * st.hy) / sl
                    seed = seed + (1.0 - dot) * (st.w.headingWeight or 20.0)
                end
            end
        end
        if s.visit[si] ~= s.gen or seed < s.gScore[si] then
            s.visit[si] = s.gen
            s.gScore[si] = seed
            s.cameFrom[si] = -1
            s.cameLink[si] = -1
            s.state[si] = STATE_OPEN
            local hdx, hdy, hdz = g.px[si] - dx0, g.py[si] - dy0, g.pz[si] - dz0
            local h = sqrt(hdx * hdx + hdy * hdy + hdz * hdz) - goalSlack
            if h < 0 then h = 0 end
            heapPush(s, si, seed + h * hScale)
        end
    end
    return st
end

-- step(st, maxExpand, deadline) -> status: at most maxExpand expansions, stopping
-- at os.clock() deadline (nil = none). 'running', 'done' or 'failed' (st.err).
function M.step(st, maxExpand, deadline)
    if st.status ~= 'running' then return st.status end

    local g, s, gen, w = st.g, st.s, st.gen, st.w
    local px, py, pz, flags = g.px, g.py, g.pz, g.flags
    local linkOff, linkTo, linkLen, linkRaw, linkNavi = g.linkOff, g.linkTo, g.linkLen, g.linkRaw, g.linkNavi
    -- The ped graph has no navi table (linkNavi all -1): the one-way branch
    -- never fires.
    local naviAttach, naviOpp, naviSame = g.naviAttach, g.naviOpp, g.naviSame
    local visit, gScore, cameFrom, cameLink, state = s.visit, s.gScore, s.cameFrom, s.cameLink, s.state
    local goalMark = s.goalMark
    local gx, gy, gz = st.gx, st.gy, st.gz
    local goalSlack = st.goalSlack or 0
    local nodeCount = g.count
    local hx, hy = st.hx, st.hy
    local headingWeight = w.headingWeight or 20.0
    local hScale = w.hScale
    local wDeadEnd, wWater, wRoadblock, wSwitched, wEmergency = w.deadEnd, w.water, w.roadblock, w.switchedOff, w.emergency
    local wNonHighway, highwayFrom, wWrongWay, oneWay, useRaw = w.nonHighway, w.highwayFrom, w.wrongWay, w.oneWay, w.useRaw
    -- Boat mode: dry land costs. nil on land.
    local wLand = w.landPenalty

    local budget = maxExpand or 3000
    local checkClock = deadline ~= nil
    local sinceClockCheck = 0
    st.slices = st.slices + 1

    -- The chunk between clock reads sizes itself from the previous chunk's time
    -- (a fixed 256 became the per-frame limit), carried across slices.
    -- MaxExpandPerFrame stays the hard cap (a 15.6 ms os.clock() tick cannot
    -- see a 3 ms budget).
    -- tan of the gradient beyond which a link is "a wall, not a road"
    local steepTan = math.tan(math.rad(w.steepAngle or 25.0))
    local wSteep = w.steep or 1.0
    local chunk = st.chunk
    local chunkStart = checkClock and os.clock() or 0

    while budget > 0 do
        local u = heapPop(s)
        if u < 0 then
            st.status = 'failed'
            st.err = 'no route found (search exhausted every reachable node)'
            return st.status
        end
        -- Lazy deletion: skip a node's stale heap copies.
        if state[u] ~= STATE_CLOSED then
            state[u] = STATE_CLOSED
            st.expanded = st.expanded + 1
            budget = budget - 1

            if goalMark[u] == gen then
                st.status = 'done'
                st.goal = u          -- whichever of the shortlist we reached
                st.cost = gScore[u]
                return st.status
            end

            local gu = gScore[u]
            local ux, uy, uz = px[u], py[u], pz[u]
            for li = linkOff[u], linkOff[u + 1] - 1 do
                local v = linkTo[li]
                -- v becomes an index for writes below: out of range would be
                -- an out-of-bounds heap write. nodes.validateGraph already
                -- guarantees it; one comparison keeps it impossible.
                if v < 0 or v >= nodeCount then
                    st.status = 'failed'
                    st.err = string.format(
                        'graph is corrupt: link %d points at node %d, outside 0..%d',
                        li, v, nodeCount - 1)
                    return st.status
                end
                if state[v] ~= STATE_CLOSED or visit[v] ~= gen then
                    local base
                    if useRaw then
                        base = linkRaw[li]
                        if base < 1 then base = 1 end
                    else
                        base = linkLen[li]
                    end

                    local fv = flags[v]
                    local mult = 1.0
                    if band(fv, FLAG_DEAD_END) ~= 0 then mult = mult * wDeadEnd end
                    if band(fv, FLAG_WATER) ~= 0 then
                        mult = mult * wWater
                    elseif wLand then
                        mult = mult * wLand
                    end
                    if band(fv, FLAG_ROADBLOCK) ~= 0 then mult = mult * wRoadblock end
                    if band(fv, FLAG_SWITCHED_OFF) ~= 0 then mult = mult * wSwitched end
                    if band(rshift(fv, 20), 0xF) == 1 then mult = mult * wEmergency end

                    -- Highway bias only while there is a long way to go (no
                    -- freeway detour for a two-block hop). Gradient: past
                    -- steepTan a link is a bank, dearer the steeper (0.086% of
                    -- links).
                    local rdx, rdy = px[v] - ux, py[v] - uy
                    local run = sqrt(rdx * rdx + rdy * rdy)
                    if run > 0.01 then
                        local rise = pz[v] - uz
                        if rise < 0 then rise = -rise end
                        local grad = rise / run
                        if grad > steepTan then
                            mult = mult * (1.0 + (wSteep - 1.0) * min(1.0, (grad - steepTan) / steepTan))
                        end
                    end

                    local dgx, dgy = px[v] - gx, py[v] - gy
                    local remaining = sqrt(dgx * dgx + dgy * dgy)
                    if wNonHighway > 1.0 and remaining > highwayFrom
                       and band(fv, FLAG_HIGHWAY) == 0 then
                        mult = mult * wNonHighway
                    end

                    -- One-way check. The navi node sits at the segment's
                    -- midpoint with m_dir pointing at m_attachedTo (all 31,466
                    -- in a stock install). Which lane field is OURS is read as
                    -- DoPathSearch's `sameLaneOnly` branch reads it: across
                    -- 1,800 divided-carriageway pairs that puts oncoming
                    -- traffic on the left (San Andreas drives on the right);
                    -- the geometric reading would put all 1,800 on the right,
                    -- and the router would take the wrong carriageway.
                    -- gps_test asserts the 1,800.
                    if oneWay and naviAttach ~= nil then
                        local ni = linkNavi[li]
                        if ni >= 0 then
                            local lanes
                            if naviAttach[ni] == v then
                                lanes = naviOpp[ni]
                            elseif naviAttach[ni] == u then
                                lanes = naviSame[ni]
                            else
                                lanes = 1 -- navi node not attached to either end
                            end
                            if lanes == 0 then mult = mult * wWrongWay end
                        end
                    end

                    local extra = 0
                    -- First move only: leaving the start against the player's
                    -- facing costs up to 2 * weight.
                    if hx and cameFrom[u] < 0 then
                        local ex, ey = px[v] - ux, py[v] - uy
                        local el = sqrt(ex * ex + ey * ey)
                        if el > 0.001 then
                            local dot = (ex * hx + ey * hy) / el
                            extra = (1.0 - dot) * headingWeight
                        end
                    end

                    local tentative = gu + base * mult + extra
                    if visit[v] ~= gen then
                        visit[v] = gen
                        state[v] = STATE_OPEN
                        gScore[v] = tentative
                        cameFrom[v] = u
                        cameLink[v] = li
                        local hz = pz[v] - gz
                        local hv = sqrt(dgx * dgx + dgy * dgy + hz * hz) - goalSlack
                        if hv < 0 then hv = 0 end
                        heapPush(s, v, tentative + hv * hScale)
                    elseif tentative < gScore[v] then
                        gScore[v] = tentative
                        cameFrom[v] = u
                        cameLink[v] = li
                        state[v] = STATE_OPEN
                        local hz = pz[v] - gz
                        local hv = sqrt(dgx * dgx + dgy * dgy + hz * hz) - goalSlack
                        if hv < 0 then hv = 0 end
                        heapPush(s, v, tentative + hv * hScale)
                    end
                end
            end

            if checkClock then
                sinceClockCheck = sinceClockCheck + 1
                if sinceClockCheck >= chunk then
                    sinceClockCheck = 0
                    local now = os.clock()
                    local elapsed = now - chunkStart
                    chunkStart = now
                    if elapsed > 0 then
                        local perExp = elapsed / chunk
                        local fits = floor((deadline - now) / perExp)
                        if fits < 64 then fits = 64
                        elseif fits > 8192 then fits = 8192 end
                        chunk = fits
                        st.chunk = chunk
                    end
                    if now >= deadline then return st.status end
                end
            end
        end
    end

    return st.status
end

-- Reconstruct the finished path: two FFI arrays and a count - node indices from
-- start to goal, and the link taken INTO each node (-1 for the first), which
-- route.lua needs for lane offsetting.
function M.reconstruct(st)
    if st.status ~= 'done' then return nil, 0 end
    local s = st.s
    local cameFrom, cameLink = s.cameFrom, s.cameLink

    local n = 0
    local cur = st.goal
    while cur >= 0 do
        n = n + 1
        if cameFrom[cur] < 0 then break end   -- any seeded start
        cur = cameFrom[cur]
        if n > st.g.count then return nil, 0 end -- cycle guard; cannot happen
    end

    local nodes = ffi.new('int32_t[?]', n)
    local links = ffi.new('int32_t[?]', n)
    cur = st.goal
    for i = n - 1, 0, -1 do
        nodes[i] = cur
        links[i] = cameLink[cur]
        cur = cameFrom[cur]
    end
    links[0] = -1
    return nodes, n, links
end

-- Debug helper: how much of the graph the last search touched.
function M.stats(st)
    return {
        expanded = st.expanded,
        slices = st.slices,
        chunk = st.chunk,
        heap = st.s.heapLen,
        cost = st.cost,
        status = st.status
    }
end

return M
