--[[
    autobind.gps.astar - incremental A* over the CSR node graph.

    The search is resumable: begin() builds a state object, step() spends a
    bounded number of expansions (or a wall-clock budget) on it and returns
    'running' until it finishes. Nothing is allocated per step, so a cross-map
    search spread over six frames costs the GC nothing.

    Relation to the retail router (CPathFind::DoPathSearch, 0x4515D0):
      - Same reachability gate. DoPathSearch bails when the two nodes'
        m_nFloodFill differ, and so does begin().
      - Same graph and same edge set (m_pNodeLinks via the CSR arrays).
      - Different cost. Retail sums m_pLinkLengths, a rounded byte per link,
        and runs a bucketed Dijkstra keyed on that integer distance. Here the
        base cost is the true 3D length between the two nodes (the byte turns
        out to be a rounded copy of it: measured over all 143,622 links in a
        stock install the ratio distance/byte is 1.0 at the first percentile
        and 1.05 at the median, with the spread all coming from links under a
        unit long). Set Gps.UseGameLinkLengths to use the byte instead and
        reproduce retail ordering exactly.
      - Flag weights are ours. Retail does not weight nodes at all; it does not
        need to, because it is picking a lane for a traffic car, not a route
        for a player.

    Admissibility: every weight above 1.0 only ever makes an edge dearer, so
    the straight-line heuristic stays admissible against them. The two things
    that can make an edge CHEAPER than its geometric length are the highway
    bias (CostHighway < 1) and the game link-length byte (which can be as low
    as half the true distance). hScale folds both in, so the heuristic never
    over-estimates and A* still returns the true optimum.
]]

local ffi = require('ffi')
-- MoonLoader exposes `bit` as a global; plain LuaJIT (the host test runner)
-- does not. Bind it either way.
local bit = rawget(_G, 'bit') or require('bit')

local M = { _VERSION = '0.1.0' }

local band, rshift = bit.band, bit.rshift
local sqrt, min, floor = math.sqrt, math.min, math.floor

local nodesM = require('fastmap.gps.nodes')
local FLAG_DEAD_END     = nodesM.FLAG_DEAD_END
local FLAG_SWITCHED_OFF = nodesM.FLAG_SWITCHED_OFF
local FLAG_ROADBLOCK    = nodesM.FLAG_ROADBLOCK
local FLAG_WATER        = nodesM.FLAG_WATER
local FLAG_HIGHWAY      = nodesM.FLAG_HIGHWAY

-- Worst case ratio of true distance to the stored link-length byte, measured
-- over a stock install: max 2.0 exactly. 0.45 leaves margin for a modded mesh.
local GAME_LENGTH_H_SCALE = 0.45

local STATE_OPEN, STATE_CLOSED = 1, 2

-- ---------------------------------------------------------------------------
-- Per-graph scratch. Allocated once and reused for every search on that graph;
-- `visit` plus a generation counter replaces clearing 30k entries per run.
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
    Turn the live Gps config table into plain numbers. Doing this once per
    search keeps every cdata index out of the inner loop, which is the single
    biggest win available here: `Gps.CostWater[0]` inside the relaxation would
    run 60k+ times per cross-map route.
]]
--[[
    `mode` is what the player is travelling in, and it changes two decisions
    the way CPathFind::DoPathSearch's own arguments do:

      'road'  - the default.
      'water' - a boat. DoPathSearch takes a `waterPath` flag that swaps it
                onto the water nodes entirely; here the water penalty is
                inverted, so the boat lanes are free and dry land is what
                costs. Snapping has to allow water nodes too (see init).
      'free'  - a bicycle or on foot. GTA-GPS-Redux passes sameLaneOnly=false
                for VEHICLE_BMX, and it is right: a cyclist is not held to the
                direction of traffic, so routing them the long way round a
                one-way system is just wrong.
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
        -- Boat lanes become the cheap thing and roads the expensive one. The
        -- highway bias is meaningless on water, so it is switched off.
        w.landPenalty = w.water
        w.water = 1.0
        w.highway = 1.0
    elseif mode == 'free' then
        w.oneWay = false
    end

    --[[
        The highway bias is applied as a PENALTY ON ORDINARY ROADS, not as a
        discount on motorways, even though the setting reads as a discount.

        The two are the same preference - the ratio between a motorway link and
        an ordinary one is 1/CostHighway either way - but a multiplier below 1.0
        makes an edge cheaper than its own length, which forces the straight-line
        heuristic to be scaled down by the same factor to stay admissible. That
        scaling is expensive: measured over four cross-map routes, dropping
        CostHighway from 1.00 to 0.50 took expansions from 24,781 to 40,637
        purely through the weakened heuristic. In game the search is limited by
        the frame budget, so that is 1.6x the frames before a route appears.

        Expressed as a penalty, every multiplier stays >= 1.0, hScale stays at
        1.0, and the same preference costs nothing extra.
    ]]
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

    Fails immediately (before any expansion) when the two nodes are in
    different flood-fill groups, which is the cheap reachability test
    DoPathSearch uses and the reason an island destination reports
    "unreachable" instead of chewing through the whole graph first.
]]
--[[
    headingX/headingY, when given, is the unit vector the player is facing.
    Picking the right start node is only half of not being told to turn round:
    from a node on a two-way street both directions are still open, so the
    FIRST link out of the start also carries a handicap when it heads back the
    way you came. Same shape and same constant as retail's node scoring -
    (1 - dot) * weight, so a full reversal costs 2 * weight world units.

    Additive and never negative, so the heuristic stays admissible.
]]
function M.begin(g, startArg, goalArg, weights, headingX, headingY, destPoint, srcPoint)
    if not g or g.count == 0 then return nil, 'graph not loaded' end

    -- Both ends accept either a single node or a shortlist. A divided road is
    -- two node chains ~19 units apart, so committing to the single nearest
    -- node at either end is a coin toss between carriageways - and the wrong
    -- one means driving past and looping back. Handing over the shortlist lets
    -- the search pick whichever is actually cheap to reach.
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

    -- Reachability: keep only the pairs that share a flood-fill group, the
    -- same gate DoPathSearch uses.
    -- Each end is filtered independently. Doing it in one nested loop and
    -- breaking on the first match keeps only ONE goal, which silently turns
    -- the whole shortlist back into a single-goal search - the bug that made
    -- the first multi-goal measurements read as no improvement at all.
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

    -- The heuristic aims at the destination POINT, not at a node, so one
    -- distance computation serves every goal. Subtracting the furthest goal's
    -- offset from that point keeps it admissible: the true cost from v to the
    -- nearest goal G is at least dist(v, point) - dist(point, G).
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
        -- Seeding cost: what it takes to reach that node from where the player
        -- actually is, so a node on the far carriageway is not free.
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

--[[
    step(st, maxExpand, deadline) -> status

    maxExpand caps expansions this slice; deadline is an os.clock() value at
    which to stop early (nil = no wall-clock cap). status is 'running',
    'done' or 'failed'; on 'failed' st.err says why.
]]
function M.step(st, maxExpand, deadline)
    if st.status ~= 'running' then return st.status end

    local g, s, gen, w = st.g, st.s, st.gen, st.w
    local px, py, pz, flags = g.px, g.py, g.pz, g.flags
    local linkOff, linkTo, linkLen, linkRaw, linkNavi = g.linkOff, g.linkTo, g.linkLen, g.linkRaw, g.linkNavi
    -- The ped graph has no navi table; its linkNavi is all -1, so the one-way
    -- branch below never fires and these stay unused.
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
    -- In boat mode the water/land roles swap: water is free and dry land is
    -- what costs. nil on land, so the branch below folds away.
    local wLand = w.landPenalty

    local budget = maxExpand or 3000
    local checkClock = deadline ~= nil
    local sinceClockCheck = 0
    st.slices = st.slices + 1

    --[[
        How many expansions to run between clock reads.

        This used to be a fixed 256, and in game that turned out to BE the
        per-frame limit rather than the budget: a live capture showed 11,876
        expansions spread over 941 ms, which is ~46 frames of exactly 256. One
        chunk was already overrunning the 3 ms budget, so the loop checked the
        clock once, found it late, and returned - never mind that
        MaxExpandPerFrame allowed ten times as much.

        So the chunk sizes itself from how long the previous one actually took.
        A slow frame backs off (it cannot overshoot by more than one chunk) and
        a fast one uses the whole budget instead of stopping at 256. It carries
        across slices on the search state, because the per-expansion cost of a
        given machine does not change between frames.

        MaxExpandPerFrame is still the hard cap, which also means a coarse
        os.clock() (some Windows configurations tick at 15.6 ms, and a 3 ms
        budget is invisible to that) cannot let a slice run away.
    ]]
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
        -- Lazy deletion: a node can sit in the heap several times, once per
        -- improvement. Skip the stale copies.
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
                --[[
                    v is read out of the graph and then used as an INDEX into
                    per-node arrays that are written to below. An out-of-range
                    value here is not a wrong route, it is an out-of-bounds
                    write into the Lua heap: it corrupts the allocator's free
                    list and crashes later, somewhere unrelated, inside
                    lj_alloc's tree walk.

                    nodes.validateGraph checks this for the whole graph at load
                    so it should never fire. It stays because the cost is one
                    comparison per edge against a cached upvalue, and the
                    failure it prevents is unattributable when it happens.
                ]]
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

                    -- Highway bias, applied only while there is still a long
                    -- way to go. This mirrors the retail preference for
                    -- trunk roads on a long haul without dragging a two-block
                    -- hop onto a freeway and back off it.
                    -- Gradient. dz over ground run; past steepTan the link is
                    -- a bank rather than a road and gets dearer the steeper it
                    -- is. See config: 0.086% of links are affected.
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

                    -- One-way check. The navi node for a segment sits at its
                    -- midpoint with m_dir pointing at m_attachedTo (verified
                    -- against all 31,466 navi nodes in a stock install: the
                    -- dot product with attachedTo - naviPos is 0.999 mean,
                    -- zero counter-examples).
                    --
                    -- Which lane field is OURS does NOT follow from that
                    -- geometry, and this file used to assume it did: navi
                    -- attached to v runs with m_dir, so read m_numSameDirLanes.
                    -- CPathFind::DoPathSearch's `sameLaneOnly` branch reads it
                    -- the other way up, and an earlier revision explained that
                    -- away as DoPathSearch searching backwards. It is not that.
                    -- DoPathSearch is right and the geometric argument is
                    -- wrong, which San Andreas itself settles:
                    --
                    --   1,800 divided-carriageway pairs (one-way highway
                    --   segments with an antiparallel neighbour 15-20 units
                    --   away across a median). Under the geometric reading,
                    --   the ONCOMING carriageway lies to the RIGHT of the
                    --   direction it calls legal, on 1,800 of 1,800 - i.e. it
                    --   has the whole map driving on the left. San Andreas
                    --   drives on the right. Read the fields the way
                    --   DoPathSearch does and all 1,800 land on the left.
                    --
                    -- Getting this backwards does not just mislabel one-way
                    -- streets: with both carriageways in the graph, the router
                    -- simply takes the other one, so a motorway leg comes out
                    -- on the wrong side of the median. gps_test asserts the
                    -- 1,800 directly.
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
                    -- First move only: leaving the start node against the way
                    -- the player is facing is worth up to 2 * weight units.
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

--[[
    Reconstruct the finished path.

    Returns two FFI arrays and a count: node indices from start to goal, and
    the link index that was taken INTO each node (-1 for the first). The link
    index is what route.lua needs for lane offsetting, and carrying it out of
    the search is free - re-deriving it later would mean a linear scan of the
    source node's links per segment.
]]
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
