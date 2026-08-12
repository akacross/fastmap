--[[
    autobind.gps.nodes - NODES*.DAT parsing, graph construction and the binary
    graph cache.

    Why disk and not memory: CPathFind streams path node areas with the world.
    Only the areas around the player are resident (m_pPathNodes[area] is null
    for the rest), so a memory-only read cannot see the far side of the map and
    cannot produce a cross-map route. The 64 files on disk are the whole graph.

    Layout ground truth is CPathFind::LoadPathFindData (0x4529F0) in the
    gta-reversed decompilation, NOT the GTAMods wiki page - the wiki's section
    order for the trailing blocks is wrong. The loader reads, in order:

        uint32 numNodes, numVehicleNodes, numPedNodes, numNaviNodes, numLinks
        CPathNode      [numNodes]           28 bytes each
        CCarPathLink   [numNaviNodes]       14 bytes each
        -- the next four blocks only when numLinks > 0, and note that three of
        -- them are sized numLinks + NUM_DYNAMIC_LINKS_PER_AREA * 12 (= +192),
        -- which is slack the engine fills in at runtime for dynamic links:
        CNodeAddress        [numLinks + 192]  4 bytes each
        CCarPathLinkAddress [numLinks]        2 bytes each
        uint8               [numLinks + 192]  link lengths
        CPathIntersectionInfo [numLinks + 192] 1 byte each

    That layout was verified against this install: the computed size matches
    the on-disk size for all 64 files exactly (0 mismatches), and every node's
    m_wNodeId equals its array index and m_wAreaId equals the file number.
    parseArea re-asserts all of that at runtime, so a modded or truncated file
    fails loudly here instead of producing a silently broken graph.

    Everything is held in FFI typed arrays. A Lua table per node would be
    ~68k tables for the two graphs; the arrays below total about 3.2 MB with
    the ped graph on, 1.7 MB without, and cost the GC nothing.
]]

local ffi = require('ffi')
-- MoonLoader exposes `bit` as a global; plain LuaJIT (the host test runner)
-- does not. Bind it either way.
local bit = rawget(_G, 'bit') or require('bit')
local cfgM = require('fastmap.gps.config')

local M = { _VERSION = '0.1.0' }

local band, rshift = bit.band, bit.rshift
local floor, sqrt, abs = math.floor, math.sqrt, math.abs

-- ---------------------------------------------------------------------------
-- Disk structs. Sizes are asserted at load; a mismatch means the compiler
-- padded something and every offset below it would be wrong.
-- ---------------------------------------------------------------------------
ffi.cdef[[
typedef struct {
    uint32_t numNodes, numVehicleNodes, numPedNodes, numNaviNodes, numLinks;
} gpsDatHeader;

/* CPathNode, 0x1C. m_next/m_prev are live pointers in memory and garbage on
   disk. m_vPos is CompressedLargeVector = FixedVector<int16, 8.0f>. */
typedef struct {
    uint32_t next, prev;
    int16_t  x, y, z;
    int16_t  totalDistFromOrigin;
    int16_t  baseLinkId;
    uint16_t areaId, nodeId;
    uint8_t  pathWidth;    /* fixed point, /16 */
    uint8_t  floodFill;
    uint32_t flags;
} gpsDatNode;

/* CCarPathLink ("navi node"), 0xE. posn is FixedVector2D<int16,8>, dir is
   FixedVector2D<int8,100>, width is FixedFloat<int8,16>. `lanes` packs
   m_numOppositeDirLanes:3, m_numSameDirLanes:3, m_bTrafficLightDirection:1. */
typedef struct {
    int16_t  x, y;
    uint16_t attachedAreaId, attachedNodeId;
    int8_t   dirX, dirY;
    uint8_t  width;
    uint8_t  lanes;
    uint16_t bits;
} gpsDatNavi;

/* CNodeAddress, 0x4 */
typedef struct { uint16_t areaId, nodeId; } gpsDatLink;
]]

assert(ffi.sizeof('gpsDatHeader') == 20, 'gps.nodes: gpsDatHeader must be 20 bytes')
assert(ffi.sizeof('gpsDatNode')   == 28, 'gps.nodes: gpsDatNode must be 28 bytes (CPathNode 0x1C)')
assert(ffi.sizeof('gpsDatNavi')   == 14, 'gps.nodes: gpsDatNavi must be 14 bytes (CCarPathLink 0xE)')
assert(ffi.sizeof('gpsDatLink')   == 4,  'gps.nodes: gpsDatLink must be 4 bytes (CNodeAddress 0x4)')

-- CPathNode::flags bit positions, transcribed from PathFind.h. MSVC packs the
-- four declared bitfield groups LSB-first into one uint32.
local NODE_NUMLINKS_MASK = 0x0000000F
M.FLAG_DEAD_END      = 0x00000010 -- m_onDeadEnd
M.FLAG_SWITCHED_OFF  = 0x00000020 -- m_isSwitchedOff
M.FLAG_ROADBLOCK     = 0x00000040 -- m_bRoadBlocks
M.FLAG_WATER         = 0x00000080 -- m_bWaterNode
M.FLAG_DONT_WANDER   = 0x00000400 -- m_bDontWander
M.FLAG_NOT_HIGHWAY   = 0x00001000 -- m_bNotHighway
M.FLAG_HIGHWAY       = 0x00002000 -- m_bHighway
local BEHAVIOUR_SHIFT = 20        -- m_nBehaviourType, 4 bits: 1 = roadblock, 2 = parking

M.NUM_AREAS   = 64  -- NUM_PATH_MAP_AREAS (8 x 8)
M.AREA_SIZE   = 750.0
M.WORLD_MIN   = -3000.0
-- Slack the engine appends to three of the trailing blocks:
-- NUM_DYNAMIC_LINKS_PER_AREA (16) * 12.
local LINK_SLACK = 192

function M.behaviourType(flags) return band(rshift(flags, BEHAVIOUR_SHIFT), 0xF) end
function M.numLinks(flags) return band(flags, NODE_NUMLINKS_MASK) end

-- (areaId, nodeId) packed into one integer, the key the spec asks for. Area is
-- 6 bits of real range and node ids stay well under 16 bits, so this is exact
-- in a double and safe as a table key.
function M.packKey(areaId, nodeId) return areaId * 65536 + nodeId end
function M.unpackKey(key) return floor(key / 65536), key % 65536 end

-- ---------------------------------------------------------------------------
-- Locating the files
-- ---------------------------------------------------------------------------

-- Path separator. MoonLoader's Lua reports '\' here on Windows and the host
-- test harness reports '/' on Linux, so building paths through this keeps one
-- code path for both. The game accepts either separator anyway.
local SEP = package.config:sub(1, 1)
M.SEP = SEP

local function join(...)
    return table.concat({ ... }, SEP)
end

-- Overridable for tests and for an install that keeps its data elsewhere.
local overrideDir = nil
function M.setPathsDir(dir) overrideDir = dir end

-- ASSUMPTION: getGameDirectory() returns the directory holding gta_sa.exe with
-- no trailing separator, which is what MoonLoader 0.26 does.
local function gameDir()
    local ok, dir = pcall(getGameDirectory)
    if ok and type(dir) == 'string' and #dir > 0 then
        return dir
    end
    return '.'
end

-- Candidate directories in priority order. modloader keeps loose replacements
-- under modloader\<anything>\ and they win over data\Paths at runtime, so a
-- user with a modded path mesh gets the mesh the game will actually use.
-- Anything inside an IMG archive is not reachable from here; see M.diagnose.
local function candidateDirs()
    local g = gameDir()
    local out, seen = {}, {}
    local function add(p)
        if p and not seen[p] then seen[p] = true; out[#out + 1] = p end
    end

    if overrideDir then add(overrideDir) end

    -- modloader subfolders, one level deep, are scanned first. findFirstFile
    -- with a *.* mask returns names only (no path), including "." and "..".
    if type(findFirstFile) == 'function' then
        pcall(function()
            local mlroot = join(g, 'modloader')
            local handle, name = findFirstFile(join(mlroot, '*'))
            if handle then
                while name do
                    if name ~= '.' and name ~= '..' then
                        add(join(mlroot, name, 'data', 'Paths'))
                        add(join(mlroot, name, 'data', 'paths'))
                    end
                    name = findNextFile(handle)
                end
                findClose(handle)
            end
        end)
    end

    add(join(g, 'data', 'Paths'))
    add(join(g, 'data', 'paths'))
    return out
end

local function fileExists(path)
    local f = io.open(path, 'rb')
    if f then f:close() return true end
    return false
end

local function nodeFile(dir, i)
    return join(dir, 'NODES' .. i .. '.DAT')
end
M.nodeFile = nodeFile

-- Resolve the directory that actually holds NODES0..63. Returns dir, err.
function M.resolvePathsDir()
    for _, dir in ipairs(candidateDirs()) do
        if fileExists(nodeFile(dir, 0)) then
            -- Require the full set before committing: a modloader folder with
            -- one replacement file and no siblings would otherwise be picked
            -- and then fail 63 times.
            local missing = nil
            for i = 0, M.NUM_AREAS - 1 do
                if not fileExists(nodeFile(dir, i)) then
                    missing = i
                    break
                end
            end
            if not missing then
                return dir, nil
            end
        end
    end
    return nil, 'no directory containing a complete NODES0..63.DAT set was found (looked under modloader\\*\\data\\Paths and data\\Paths)'
end

-- Read a whole file into a 4-byte-aligned FFI buffer. Alignment matters: the
-- parser casts struct pointers straight into this buffer, and a Lua string's
-- data has no alignment guarantee. Allocating as uint32_t[] does.
local function readFileAligned(path)
    local f = io.open(path, 'rb')
    if not f then return nil, 0, 'cannot open ' .. path end
    local data = f:read('*a')
    f:close()
    if not data or #data == 0 then return nil, 0, 'empty file ' .. path end
    local n = #data
    local words = ffi.new('uint32_t[?]', floor(n / 4) + 1)
    ffi.copy(words, data, n)
    return ffi.cast('uint8_t*', words), n, nil, words -- words is the anchor
end

-- ---------------------------------------------------------------------------
-- Source fingerprint
--
-- Used to invalidate the cache when the NODES files change. Reading all 3.5 MB
-- just to hash it would cost as much as parsing, so the fingerprint mixes each
-- file's size and header counts with its first and last 512 bytes. That is
-- enough to catch any real edit (a path-node editor rewrites whole files) but
-- it is a fingerprint, not a checksum: a change confined to the middle of a
-- file that preserves every count would not be seen. Set Gps.UseCache to false
-- if you are actively editing path meshes.
-- ---------------------------------------------------------------------------
local function fnv1a(hash, str)
    for i = 1, #str do
        hash = bit.bxor(hash, str:byte(i))
        -- 16777619, as a shift/add chain so it stays inside int32
        hash = band(hash + bit.lshift(hash, 1) + bit.lshift(hash, 4)
                         + bit.lshift(hash, 7) + bit.lshift(hash, 8)
                         + bit.lshift(hash, 24), 0xFFFFFFFF)
    end
    return hash
end

function M.fingerprint(dir)
    local h = 0x811C9DC5
    for i = 0, M.NUM_AREAS - 1 do
        local path = nodeFile(dir, i)
        local f = io.open(path, 'rb')
        if not f then return nil, 'missing ' .. path end
        local size = f:seek('end')
        f:seek('set', 0)
        local head = f:read(512) or ''
        if size > 1024 then
            f:seek('set', size - 512)
        end
        local tail = f:read(512) or ''
        f:close()
        h = fnv1a(h, tostring(size))
        h = fnv1a(h, head)
        h = fnv1a(h, tail)
    end
    -- bit.band hands back a SIGNED 32-bit result in LuaJIT, so half the
    -- fingerprint space comes out negative. The cache stores it in a uint32_t,
    -- which wraps it, and the comparison on the way back in would then never
    -- match. Normalise to unsigned here, once, so both sides agree.
    if h < 0 then h = h + 4294967296 end
    return h
end

-- ---------------------------------------------------------------------------
-- Graph containers
-- ---------------------------------------------------------------------------

-- A graph is CSR: node i owns links [linkOff[i], linkOff[i+1]).
local function newGraph(nodeCount, linkCap, naviCount)
    return {
        count     = nodeCount,
        linkCount = 0,
        naviCount = naviCount or 0,

        px = ffi.new('float[?]',  nodeCount > 0 and nodeCount or 1),
        py = ffi.new('float[?]',  nodeCount > 0 and nodeCount or 1),
        pz = ffi.new('float[?]',  nodeCount > 0 and nodeCount or 1),
        flags = ffi.new('uint32_t[?]', nodeCount > 0 and nodeCount or 1),
        flood = ffi.new('uint8_t[?]',  nodeCount > 0 and nodeCount or 1),
        width = ffi.new('uint8_t[?]',  nodeCount > 0 and nodeCount or 1),
        linkOff = ffi.new('int32_t[?]', nodeCount + 1),

        linkTo   = ffi.new('int32_t[?]', linkCap > 0 and linkCap or 1),
        linkLen  = ffi.new('float[?]',   linkCap > 0 and linkCap or 1),
        linkRaw  = ffi.new('uint8_t[?]', linkCap > 0 and linkCap or 1),
        linkNavi = ffi.new('int32_t[?]', linkCap > 0 and linkCap or 1),

        naviAttach = ffi.new('int32_t[?]', (naviCount or 0) > 0 and naviCount or 1),
        naviOpp    = ffi.new('uint8_t[?]', (naviCount or 0) > 0 and naviCount or 1),
        naviSame   = ffi.new('uint8_t[?]', (naviCount or 0) > 0 and naviCount or 1),
        naviWidth  = ffi.new('uint8_t[?]', (naviCount or 0) > 0 and naviCount or 1),

        areaBase = ffi.new('int32_t[65]')
    }
end

-- Copy the link arrays down to their real length once the fill pass knows it.
-- They are allocated at the total link-address count across all areas, which
-- over-provisions by whatever the other node type owns.
local function shrinkLinks(g)
    local n = g.linkCount
    if n == 0 then n = 1 end
    local to   = ffi.new('int32_t[?]', n)
    local len  = ffi.new('float[?]',   n)
    local raw  = ffi.new('uint8_t[?]', n)
    local navi = ffi.new('int32_t[?]', n)
    ffi.copy(to,   g.linkTo,   n * 4)
    ffi.copy(len,  g.linkLen,  n * 4)
    ffi.copy(raw,  g.linkRaw,  n)
    ffi.copy(navi, g.linkNavi, n * 4)
    g.linkTo, g.linkLen, g.linkRaw, g.linkNavi = to, len, raw, navi
end

M.newGraph = newGraph

-- ---------------------------------------------------------------------------
-- Parsing
-- ---------------------------------------------------------------------------

-- Header-only read, for sizing. Returns a table or nil, err.
local function readHeader(path)
    local f = io.open(path, 'rb')
    if not f then return nil, 'cannot open ' .. path end
    local size = f:seek('end')
    f:seek('set', 0)
    local raw = f:read(20)
    f:close()
    if not raw or #raw < 20 then return nil, 'short header in ' .. path end

    local buf = ffi.new('uint32_t[5]')
    ffi.copy(buf, raw, 20)
    local h = {
        size = size,
        numNodes = buf[0], numVeh = buf[1], numPed = buf[2],
        numNavi = buf[3], numLinks = buf[4]
    }
    if h.numNodes ~= h.numVeh + h.numPed then
        return nil, string.format('%s: numNodes %d ~= numVehicleNodes %d + numPedNodes %d',
            path, h.numNodes, h.numVeh, h.numPed)
    end
    -- The size identity is the strongest single check on the whole layout.
    local expect = 20 + 28 * h.numNodes + 14 * h.numNavi
    if h.numLinks > 0 then
        local slack = h.numLinks + LINK_SLACK
        expect = expect + 4 * slack + 2 * h.numLinks + slack + slack
    end
    if expect ~= size then
        return nil, string.format('%s: size %d but the CPathNode/CCarPathLink layout predicts %d '
            .. '(numNodes=%d numNavi=%d numLinks=%d) - the file is modded, truncated, or the '
            .. 'struct layout differs from CPathFind::LoadPathFindData',
            path, size, expect, h.numNodes, h.numNavi, h.numLinks)
    end
    return h
end

M.readHeader = readHeader

--[[
    Build the graphs. This is a coroutine so the caller can spend a bounded
    slice of each frame on it: it yields a progress table
    { phase, done, total } whenever the budget for the current slice runs out.

    opts = { dir, pedGraph, budgetMs, onLog }

    Returns (via the final yield's return value) a table:
        { veh = graph, ped = graph|nil, dir = ..., fingerprint = ..., stats = {...} }
    or (nil, err).
]]
function M.createBuilder(opts)
    opts = opts or {}
    return coroutine.create(function()
        local budgetMs = (opts.budgetMs or 3.0) / 1000.0
        local dir = opts.dir
        if not dir then
            local err
            dir, err = M.resolvePathsDir()
            if not dir then return nil, err end
        end

        local slice = os.clock()
        local function checkBudget(phase, done, total)
            if os.clock() - slice >= budgetMs then
                coroutine.yield({ phase = phase, done = done, total = total })
                slice = os.clock()
            end
        end

        -- ---- pass 1: headers, for exact allocation ----------------------
        local heads = {}
        local totalVeh, totalPed, totalNavi, totalLinks = 0, 0, 0, 0
        for i = 0, M.NUM_AREAS - 1 do
            local h, err = readHeader(nodeFile(dir, i))
            if not h then return nil, err end
            heads[i] = h
            totalVeh = totalVeh + h.numVeh
            totalPed = totalPed + h.numPed
            totalNavi = totalNavi + h.numNavi
            totalLinks = totalLinks + h.numLinks
            checkBudget('headers', i + 1, M.NUM_AREAS)
        end

        local veh = newGraph(totalVeh, totalLinks, totalNavi)
        local ped = opts.pedGraph and newGraph(totalPed, totalLinks, 0) or nil

        -- Global index bases. Vehicle nodes occupy local indices [0, numVeh)
        -- of an area and ped nodes [numVeh, numNodes), which is the split
        -- CPathFind::GetPathNodesInArea uses.
        local vehBase, pedBase, naviBase = {}, {}, {}
        do
            local v, p, n = 0, 0, 0
            for i = 0, M.NUM_AREAS - 1 do
                vehBase[i], pedBase[i], naviBase[i] = v, p, n
                veh.areaBase[i] = v
                if ped then ped.areaBase[i] = p end
                v = v + heads[i].numVeh
                p = p + heads[i].numPed
                n = n + heads[i].numNavi
            end
            veh.areaBase[64] = v
            if ped then ped.areaBase[64] = p end
        end

        -- ---- pass 2: fill ----------------------------------------------
        local dropped = { crossType = 0, badArea = 0, badNavi = 0 }

        -- Node records are needed twice (once to place positions, once to
        -- resolve link targets), so positions go in first for every area and
        -- links are resolved in a second sweep. Both sweeps re-read the file;
        -- the OS page cache makes the second read effectively free and it
        -- keeps peak memory to one file.
        --[[
            `held` is not decoration. readFileAligned hands back a uint8_t*
            cast INTO a uint32_t array, and an ffi.cast pointer owns nothing -
            it does not keep the array it points at alive. The only reference
            is whatever the caller keeps.

            A plain local does not do that job: LuaJIT is free to collect a
            value whose local slot is never read again, and `anchor = nil`
            after the call is a write, not a read, so it creates no use. The
            allocation could therefore be collected while `fn` was still
            dereferencing `base` - a use-after-free in the middle of parsing
            3.5 MB of node data, which is the sort of thing that shows up much
            later as an access violation inside the Lua allocator rather than
            here.

            Assigning to an upvalue is a genuine reachability edge from the
            running closure, so the buffer cannot go anywhere until the next
            iteration replaces it.
        ]]
        local held
        local function forEachArea(phase, fn)
            for i = 0, M.NUM_AREAS - 1 do
                local base, size, err, anchor = readFileAligned(nodeFile(dir, i))
                if not base then held = nil return err end
                held = anchor
                local perr = fn(i, base, size, heads[i])
                if perr then held = nil return perr end
                checkBudget(phase, i + 1, M.NUM_AREAS)
            end
            held = nil
        end

        -- Sweep A: node positions/flags, and the navi table.
        local err = forEachArea('nodes', function(area, base, size, h)
            local nodes = ffi.cast('gpsDatNode*', base + 20)
            local nv, np = h.numVeh, h.numPed
            for k = 0, h.numNodes - 1 do
                local nd = nodes[k]
                -- The two invariants the rest of this file relies on.
                if nd.areaId ~= area then
                    return string.format('NODES%d.DAT node %d: m_wAreaId is %d, expected %d',
                        area, k, nd.areaId, area)
                end
                if nd.nodeId ~= k then
                    return string.format('NODES%d.DAT node %d: m_wNodeId is %d, expected the array index',
                        area, k, nd.nodeId)
                end
                local g, gi
                if k < nv then
                    g, gi = veh, vehBase[area] + k
                elseif ped then
                    g, gi = ped, pedBase[area] + (k - nv)
                end
                if g then
                    g.px[gi] = nd.x / 8.0
                    g.py[gi] = nd.y / 8.0
                    g.pz[gi] = nd.z / 8.0
                    g.flags[gi] = nd.flags
                    g.flood[gi] = nd.floodFill
                    g.width[gi] = nd.pathWidth
                end
            end

            local navi = ffi.cast('gpsDatNavi*', base + 20 + 28 * h.numNodes)
            local nb = naviBase[area]
            for k = 0, h.numNavi - 1 do
                local nv2 = navi[k]
                local gi = nb + k
                -- m_attachedTo resolved to a global vehicle-node index.
                local ta, tn = nv2.attachedAreaId, nv2.attachedNodeId
                local target = -1
                if ta < M.NUM_AREAS and heads[ta] and tn < heads[ta].numVeh then
                    target = vehBase[ta] + tn
                else
                    dropped.badNavi = dropped.badNavi + 1
                end
                veh.naviAttach[gi] = target
                -- Bitfield byte: opposite:3 | same:3 | trafficLightDir:1 | unused:1
                veh.naviOpp[gi]  = band(nv2.lanes, 0x7)
                veh.naviSame[gi] = band(rshift(nv2.lanes, 3), 0x7)
                veh.naviWidth[gi] = nv2.width
            end
            return nil
        end)
        if err then return nil, err end

        -- Sweep B: links. CSR offsets are written as we go, so node order
        -- inside a graph must match sweep A exactly (it does: same loop shape).
        local function fillLinks(g, isPed)
            local cursor = 0
            g.linkOff[0] = 0
            return function(area, base, size, h)
                local nodes = ffi.cast('gpsDatNode*', base + 20)
                local linkBase = base + 20 + 28 * h.numNodes + 14 * h.numNavi
                local links = ffi.cast('gpsDatLink*', linkBase)
                local naviLinks, linkLens
                if h.numLinks > 0 then
                    local slack = h.numLinks + LINK_SLACK
                    naviLinks = ffi.cast('uint16_t*', linkBase + 4 * slack)
                    linkLens  = ffi.cast('uint8_t*',  linkBase + 4 * slack + 2 * h.numLinks)
                end

                local first = isPed and h.numVeh or 0
                local last  = isPed and (h.numNodes - 1) or (h.numVeh - 1)
                for k = first, last do
                    local nd = nodes[k]
                    local gi = isPed and (pedBase[area] + (k - h.numVeh)) or (vehBase[area] + k)
                    local n = band(nd.flags, NODE_NUMLINKS_MASK)
                    local x0, y0, z0 = g.px[gi], g.py[gi], g.pz[gi]
                    for j = 0, n - 1 do
                        local li = nd.baseLinkId + j
                        if li < 0 or li >= h.numLinks then
                            dropped.badArea = dropped.badArea + 1
                        else
                            local la = links[li]
                            local ta, tn = la.areaId, la.nodeId
                            local ok, ti = false, -1
                            if ta < M.NUM_AREAS and heads[ta] then
                                local th = heads[ta]
                                if isPed then
                                    if tn >= th.numVeh and tn < th.numNodes then
                                        ok, ti = true, pedBase[ta] + (tn - th.numVeh)
                                    end
                                else
                                    if tn < th.numVeh then
                                        ok, ti = true, vehBase[ta] + tn
                                    end
                                end
                            end
                            if not ok then
                                dropped.crossType = dropped.crossType + 1
                            else
                                local dx = g.px[ti] - x0
                                local dy = g.py[ti] - y0
                                local dz = g.pz[ti] - z0
                                g.linkTo[cursor] = ti
                                g.linkLen[cursor] = sqrt(dx * dx + dy * dy + dz * dz)
                                g.linkRaw[cursor] = linkLens and linkLens[li] or 0
                                if (not isPed) and naviLinks then
                                    -- CCarPathLinkAddress: linkId:10 | areaId:6
                                    local addr = naviLinks[li]
                                    if addr == 0xFFFF then
                                        g.linkNavi[cursor] = -1
                                    else
                                        local na = rshift(addr, 10)
                                        local ni = band(addr, 0x3FF)
                                        if na < M.NUM_AREAS and heads[na] and ni < heads[na].numNavi then
                                            g.linkNavi[cursor] = naviBase[na] + ni
                                        else
                                            g.linkNavi[cursor] = -1
                                            dropped.badNavi = dropped.badNavi + 1
                                        end
                                    end
                                else
                                    g.linkNavi[cursor] = -1
                                end
                                cursor = cursor + 1
                            end
                        end
                    end
                    g.linkOff[gi + 1] = cursor
                end
                g.linkCount = cursor
                return nil
            end
        end

        err = forEachArea('links', fillLinks(veh, false))
        if err then return nil, err end
        shrinkLinks(veh)

        if ped then
            err = forEachArea('pedlinks', fillLinks(ped, true))
            if err then return nil, err end
            shrinkLinks(ped)
        end

        -- Validate what we just built, not only what we load. If the parser
        -- ever produces an out-of-range index it must be caught here, before
        -- anything indexes an array with it, and before it is written to a
        -- cache that would reproduce the fault on every future launch.
        local verr = M.validateGraph(veh)
        if verr then return nil, 'vehicle graph: ' .. verr end
        if ped then
            verr = M.validateGraph(ped)
            if verr then return nil, 'ped graph: ' .. verr end
        end

        local fp = M.fingerprint(dir)

        return {
            dir = dir,
            fingerprint = fp,
            veh = veh,
            ped = ped,
            stats = {
                vehNodes = veh.count, vehLinks = veh.linkCount, navi = veh.naviCount,
                pedNodes = ped and ped.count or 0, pedLinks = ped and ped.linkCount or 0,
                dropped = dropped
            }
        }
    end)
end

-- ---------------------------------------------------------------------------
-- Binary cache
--
-- One file, written as: a fixed header, then each graph's arrays back to back,
-- every section padded to a 4-byte boundary. Reading maps pointers straight
-- into a single aligned allocation instead of copying array by array, so a
-- cached load is one file read plus 20-odd ffi.casts.
-- ---------------------------------------------------------------------------

-- Section descriptor list, walked identically by the writer and the reader.
-- { field, ctype, elementSize, countKey }
local SECTIONS = {
    { 'px',       'float*',    4, 'count' },
    { 'py',       'float*',    4, 'count' },
    { 'pz',       'float*',    4, 'count' },
    { 'flags',    'uint32_t*', 4, 'count' },
    { 'linkOff',  'int32_t*',  4, 'count1' },
    { 'flood',    'uint8_t*',  1, 'count' },
    { 'width',    'uint8_t*',  1, 'count' },
    { 'linkTo',   'int32_t*',  4, 'linkCount' },
    { 'linkLen',  'float*',    4, 'linkCount' },
    { 'linkNavi', 'int32_t*',  4, 'linkCount' },
    { 'linkRaw',  'uint8_t*',  1, 'linkCount' },
    { 'naviAttach', 'int32_t*', 4, 'naviCount' },
    { 'naviOpp',    'uint8_t*', 1, 'naviCount' },
    { 'naviSame',   'uint8_t*', 1, 'naviCount' },
    { 'naviWidth',  'uint8_t*', 1, 'naviCount' },
    { 'areaBase', 'int32_t*',  4, 'const65' }
}

local function sectionCount(g, key)
    if key == 'count' then return g.count end
    if key == 'count1' then return g.count + 1 end
    if key == 'const65' then return 65 end
    return g[key] or 0
end

local function align4(n) return n + ((4 - n % 4) % 4) end

local CACHE_MAGIC = 'AGPS'

--[[
    FNV-1a over the cache payload, word at a time.

    This exists because the fingerprint validates the SOURCE files, not this
    file. A cache truncated by a crash mid-write, or corrupted on disk, passed
    the magic, version, fingerprint and section-length checks and was then
    trusted absolutely - and its contents are used as ARRAY INDICES: astar
    writes gScore at the index it reads out of linkTo. So bad bytes on disk
    become out-of-bounds writes into the Lua heap, which corrupts the
    allocator's free list and crashes later, somewhere else entirely, inside
    lj_alloc.

    Word-at-a-time keeps it to ~430k iterations for a 1.7 MB cache, a couple of
    milliseconds, which is nothing against the load it protects.
]]
local function payloadChecksum(words, wordCount, fromWord)
    local h = 0x811C9DC5
    for i = fromWord, wordCount - 1 do
        local v = words[i]
        h = bit.bxor(h, band(v, 0xFF))
        h = band(h * 16777619, 0xFFFFFFFF)
        h = bit.bxor(h, band(rshift(v, 8), 0xFF))
        h = band(h * 16777619, 0xFFFFFFFF)
        h = bit.bxor(h, band(rshift(v, 16), 0xFF))
        h = band(h * 16777619, 0xFFFFFFFF)
        h = bit.bxor(h, rshift(v, 24))
        h = band(h * 16777619, 0xFFFFFFFF)
    end
    if h < 0 then h = h + 4294967296 end
    return h
end

function M.writeCache(path, built)
    local graphs = { built.veh }
    if built.ped then graphs[2] = built.ped end

    -- Header: magic(4) version(4) fingerprint(4) numGraphs(4) checksum(4)
    --         then per graph: count(4) linkCount(4) naviCount(4)
    local HEAD_WORDS = 5
    local head = ffi.new('uint32_t[?]', HEAD_WORDS + 3 * #graphs)
    ffi.copy(head, CACHE_MAGIC, 4)
    head[1] = cfgM.CACHE_VERSION
    head[2] = built.fingerprint or 0
    head[3] = #graphs
    head[4] = 0 -- checksum, filled in below
    for i, g in ipairs(graphs) do
        head[HEAD_WORDS + (i - 1) * 3]     = g.count
        head[HEAD_WORDS + (i - 1) * 3 + 1] = g.linkCount
        head[HEAD_WORDS + (i - 1) * 3 + 2] = g.naviCount
    end

    -- Build the payload in memory first so it can be checksummed, and so the
    -- file can be written in one go.
    local parts = {}
    local pad = string.rep('\0', 4)
    for _, g in ipairs(graphs) do
        for _, sec in ipairs(SECTIONS) do
            local n = sectionCount(g, sec[4])
            local bytes = n * sec[3]
            if bytes > 0 then parts[#parts + 1] = ffi.string(g[sec[1]], bytes) end
            local padding = align4(bytes) - bytes
            if padding > 0 then parts[#parts + 1] = pad:sub(1, padding) end
        end
    end
    local payload = table.concat(parts)

    local pw = ffi.new('uint32_t[?]', floor(#payload / 4) + 1)
    ffi.copy(pw, payload, #payload)
    head[4] = payloadChecksum(pw, floor(#payload / 4), 0)

    -- Written to a temporary file and moved into place. A crash part-way
    -- through a direct write leaves a half cache that still passes every
    -- header check on the next launch, which is how a single crash used to
    -- become a permanent one.
    local tmp = path .. '.tmp'
    local f, ferr = io.open(tmp, 'wb')
    if not f then return false, ferr or ('cannot write ' .. tmp) end
    local headBytes = (HEAD_WORDS + 3 * #graphs) * 4
    f:write(ffi.string(head, headBytes))
    f:write(payload)
    f:close()

    os.remove(path)
    local rok, rerr = os.rename(tmp, path)
    if not rok then
        os.remove(tmp)
        return false, 'cannot move cache into place: ' .. tostring(rerr)
    end
    return true, headBytes + #payload
end

-- Returns { veh, ped, fingerprint } or nil, err.
function M.readCache(path, expectFingerprint)
    local f = io.open(path, 'rb')
    if not f then return nil, 'no cache file' end
    local data = f:read('*a')
    f:close()
    if not data or #data < 16 then return nil, 'cache too small' end
    if data:sub(1, 4) ~= CACHE_MAGIC then return nil, 'cache magic mismatch' end

    local n = #data
    local words = ffi.new('uint32_t[?]', floor(n / 4) + 1)
    ffi.copy(words, data, n)
    local base = ffi.cast('uint8_t*', words)
    local head = ffi.cast('uint32_t*', base)

    if head[1] ~= cfgM.CACHE_VERSION then
        return nil, string.format('cache version %d, want %d', head[1], cfgM.CACHE_VERSION)
    end
    if expectFingerprint and head[2] ~= expectFingerprint then
        return nil, 'cache fingerprint does not match the NODES files'
    end
    local numGraphs = head[3]
    if numGraphs < 1 or numGraphs > 2 then return nil, 'cache graph count out of range' end

    -- Checksum the payload. The fingerprint above says the NODES files are
    -- unchanged; it says nothing about whether THIS file is intact.
    local HEAD_WORDS = 5
    local headBytes = (HEAD_WORDS + 3 * numGraphs) * 4
    if n < headBytes then return nil, 'cache header truncated' end
    local payloadWords = floor((n - headBytes) / 4)
    local want = head[4]
    local got = payloadChecksum(ffi.cast('uint32_t*', base + headBytes), payloadWords, 0)
    if want ~= got then
        return nil, string.format('cache payload checksum 0x%08X, want 0x%08X - file is damaged', got, want)
    end

    -- Every array below is an ffi.cast INTO `words`, and a cast pointer owns
    -- nothing. The anchor therefore goes on each GRAPH table, not only on this
    -- wrapper: astar holds a graph directly (st.g, and its scratch cache is
    -- keyed on it), so a graph that outlives the wrapper - which is exactly
    -- what happens on a rebuild, when state.graphs is dropped - would
    -- otherwise be left pointing at freed memory.
    local out = { fingerprint = head[2], _anchor = words }
    local off = headBytes
    for gi = 1, numGraphs do
        local g = {
            count     = head[HEAD_WORDS + (gi - 1) * 3],
            linkCount = head[HEAD_WORDS + (gi - 1) * 3 + 1],
            naviCount = head[HEAD_WORDS + (gi - 1) * 3 + 2],
            _anchor   = words  -- see above: the arrays are casts into this
        }
        for _, sec in ipairs(SECTIONS) do
            local cnt = sectionCount(g, sec[4])
            local bytes = cnt * sec[3]
            if off + bytes > n then
                return nil, string.format('cache truncated at section %s (need %d bytes, have %d)',
                    sec[1], bytes, n - off)
            end
            g[sec[1]] = ffi.cast(sec[2], base + off)
            off = off + align4(bytes)
        end
        local verr = M.validateGraph(g)
        if verr then return nil, 'cache ' .. verr end
        out[gi == 1 and 'veh' or 'ped'] = g
    end
    return out
end

--[[
    Structural validation of a graph, whatever produced it.

    The checksum proves the bytes are the bytes that were written. This proves
    the bytes mean something: that every index the search will follow lands
    inside the arrays it will index. Without it a plausible-but-wrong graph
    turns straight into out-of-bounds writes, because astar uses linkTo values
    as indices into per-node arrays.

    O(nodes + links) - about 93k comparisons for the vehicle graph, well under
    a millisecond, and it runs once per load.

    Returns nil when the graph is sound, or a description of the first fault.
]]
function M.validateGraph(g)
    if type(g.count) ~= 'number' or g.count < 0 or g.count > 5000000 then
        return 'node count out of range (' .. tostring(g.count) .. ')'
    end
    if type(g.linkCount) ~= 'number' or g.linkCount < 0 or g.linkCount > 20000000 then
        return 'link count out of range (' .. tostring(g.linkCount) .. ')'
    end

    local count, linkCount = g.count, g.linkCount
    local linkOff, linkTo = g.linkOff, g.linkTo

    if linkOff[0] ~= 0 then
        return 'CSR does not start at 0 (linkOff[0] = ' .. tostring(linkOff[0]) .. ')'
    end
    if linkOff[count] ~= linkCount then
        return string.format('CSR ends at %d, expected linkCount %d', linkOff[count], linkCount)
    end
    for i = 0, count - 1 do
        local a, b = linkOff[i], linkOff[i + 1]
        if a > b or a < 0 or b > linkCount then
            return string.format('CSR offsets broken at node %d (%d..%d, linkCount %d)',
                i, a, b, linkCount)
        end
    end
    -- The one that matters most: every link target is used as an array index.
    for li = 0, linkCount - 1 do
        local v = linkTo[li]
        if v < 0 or v >= count then
            return string.format('link %d points at node %d, outside 0..%d', li, v, count - 1)
        end
    end
    -- areaBase partitions the node array in order.
    local ab = g.areaBase
    if ab[0] ~= 0 or ab[64] ~= count then
        return string.format('areaBase spans %d..%d, expected 0..%d', ab[0], ab[64], count)
    end
    for a = 0, 63 do
        if ab[a] > ab[a + 1] then
            return string.format('areaBase not monotonic at area %d (%d > %d)', a, ab[a], ab[a + 1])
        end
    end
    -- navi links are indices too, where present.
    local naviCount, linkNavi = g.naviCount, g.linkNavi
    for li = 0, linkCount - 1 do
        local ni = linkNavi[li]
        if ni >= naviCount then
            return string.format('link %d has navi index %d, outside 0..%d', li, ni, naviCount - 1)
        end
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- Queries on a built graph
-- ---------------------------------------------------------------------------

-- The area a world position falls in, mirroring CPathFind::FindXRegionForCoors
-- / FindYRegionForCoors: an 8 x 8 grid of 750-unit cells over -3000..3000.
function M.areaForCoords(x, y)
    local ax = floor((x - M.WORLD_MIN) / M.AREA_SIZE)
    local ay = floor((y - M.WORLD_MIN) / M.AREA_SIZE)
    if ax < 0 then ax = 0 elseif ax > 7 then ax = 7 end
    if ay < 0 then ay = 0 elseif ay > 7 then ay = 7 end
    return ay * 8 + ax -- CPathFind::GetAreaIdFromXY
end

--[[
    Nearest node to a world position, restricted to the areas that can hold a
    node within maxDist. Stands in for CPathFind::FindNodeClosestToCoors, minus
    the bBoatsOnly / low-traffic filters (which need live CCarCtrl state).

    excludeWater keeps a car route off the boat lanes when a land node exists.

    zMode decides how the height axis is treated, and it matters far more than
    it looks:

      'deck'  - the caller's z is a real, trusted height. Only nodes within
                zTolerance of it are considered; if none exist the search falls
                back to the whole radius with the height difference weighted by
                Z_FALLBACK_WEIGHT.
      'flat'  - the caller's z is meaningless (a map click, a zone centroid).
                Height is ignored entirely.
      nil     - plain 3D distance. Kept for callers that genuinely want it.

    Why 'deck' exists: San Andreas stacks roads. Standing on the street in
    Idlewood at (1610, -1700, 13), the nearest node in plain 3D is the ELEVATED
    FREEWAY deck 14 units overhead - so a route started there began on a
    motorway with no ramp anywhere near, which is exactly the "it is trying to
    route me up a road I cannot drive up" failure. The same happens in reverse
    over the sunken roads north of Idlewood, which sit around z 2 under a street
    at z 12. Gating on height first removes the whole class.

    Why 'flat' exists: a map waypoint carries whatever z the click produced,
    routinely 0, and a POI is a zone centroid with no height at all. Feeding
    that into a 3D distance does not ignore height, it actively biases the
    result towards whichever nearby road happens to sit lowest - the sunken
    roads above, for instance. Ignoring the axis is correct there; pretending
    z = 0 is a position is not.

    Returns index, distance (2D under 'flat'), or -1.
]]
local Z_FALLBACK_WEIGHT = 4.0

--[[
    Optional direction bias, mirroring CPathFind::FindNodeClosestToCoorsFavour
    Direction (0x44FCE0). Retail scores a candidate as

        |dx| + |dy| + 3*|dz| - (dir . normalize(toNode) - 1) * 20

    i.e. a Manhattan distance with a 3x height weight, plus up to 40 units of
    handicap for a node that is behind you. The direction term is reproduced
    exactly; the distance term stays Euclidean and keeps the height GATE from
    findClosestNode, because that gate is what stops a snap crossing between
    stacked roads and retail's soft 3x weight does not.

    dirX/dirY must already be a unit vector. nil disables the whole term.
]]
function M.findClosestNode(g, x, y, z, maxDist, excludeWater, zMode, zTolerance, dirX, dirY, dirWeight)
    if not g or g.count == 0 then return -1, 0 end
    maxDist = maxDist or 200.0
    zTolerance = zTolerance or 7.0

    local px, py, pz, flags = g.px, g.py, g.pz, g.flags
    local areaBase = g.areaBase
    local waterFlag = M.FLAG_WATER

    local ax0 = floor((x - maxDist - M.WORLD_MIN) / M.AREA_SIZE)
    local ax1 = floor((x + maxDist - M.WORLD_MIN) / M.AREA_SIZE)
    local ay0 = floor((y - maxDist - M.WORLD_MIN) / M.AREA_SIZE)
    local ay1 = floor((y + maxDist - M.WORLD_MIN) / M.AREA_SIZE)
    if ax0 < 0 then ax0 = 0 end
    if ay0 < 0 then ay0 = 0 end
    if ax1 > 7 then ax1 = 7 end
    if ay1 > 7 then ay1 = 7 end

    if dirX then
        local dl = sqrt(dirX * dirX + dirY * dirY)
        if dl < 0.001 then dirX, dirY = nil, nil else dirX, dirY = dirX / dl, dirY / dl end
    end
    dirWeight = dirWeight or 20.0

    -- pass 0 = height-gated (2D within tolerance), pass 1 = weighted fallback.
    -- 'flat' and nil only ever run the single pass that suits them.
    local firstPass = (zMode == 'deck') and 0 or 1
    for pass = firstPass, 1 do
        -- With a direction the score is a linear distance plus a handicap, so
        -- the cutoff is maxDist plus the worst the handicap can be.
        local best, bestD2 = -1, dirX and (maxDist + 2 * dirWeight) or (maxDist * maxDist)
        for ay = ay0, ay1 do
            for ax = ax0, ax1 do
                local area = ay * 8 + ax
                local lo, hi = areaBase[area], areaBase[area + 1]
                for i = lo, hi - 1 do
                    if not (excludeWater and band(flags[i], waterFlag) ~= 0) then
                        local dz = pz[i] - z
                        local skip = false
                        if pass == 0 then
                            if dz > zTolerance or dz < -zTolerance then
                                skip = true
                            else
                                dz = 0 -- inside the tolerance, rank on ground distance
                            end
                        elseif zMode == 'flat' then
                            dz = 0
                        elseif zMode == 'deck' then
                            dz = dz * Z_FALLBACK_WEIGHT
                        end
                        if not skip then
                            local dx = px[i] - x
                            local dy = py[i] - y
                            local d2 = dx * dx + dy * dy + dz * dz
                            if dirX then
                                -- Scored linearly so the direction handicap,
                                -- which is in world units, is commensurate.
                                local d = sqrt(d2)
                                local flat = sqrt(dx * dx + dy * dy)
                                local score = d
                                if flat > 0.001 then
                                    local dot = (dx * dirX + dy * dirY) / flat
                                    score = d + (1.0 - dot) * dirWeight
                                end
                                if score < bestD2 then bestD2 = score; best = i end
                            elseif d2 < bestD2 then
                                bestD2 = d2; best = i
                            end
                        end
                    end
                end
            end
        end
        if best >= 0 then
            -- Report the true distance, not the score.
            local dx, dy, dz = g.px[best] - x, g.py[best] - y, g.pz[best] - z
            return best, sqrt(dx * dx + dy * dy + dz * dz)
        end
    end

    -- Nothing on land nearby: retry including water nodes rather than fail, so
    -- a dock or a jetty still snaps to something.
    if excludeWater then
        return M.findClosestNode(g, x, y, z, maxDist, false, zMode, zTolerance, dirX, dirY, dirWeight)
    end
    return -1, 0
end

--[[
    The K best candidates, same scoring as findClosestNode.

    A divided road is two separate node chains about 19 units apart (measured:
    median 19, p10 13, p90 32 on the highways). Snapping a destination to the
    single nearest node therefore lands on whichever carriageway happens to be
    closer, which is a coin toss - and when it lands on the far one the route
    has to drive past and loop back to reach it. Measured over 120 routes,
    committing to the nearest node made 44 of them longer than choosing the
    best of the six nearest, by up to 2,181 units.

    So the caller hands the whole shortlist to the search and lets it decide
    which one is actually cheap to reach. Returns an array of node indices,
    nearest first, and their distances.
]]
function M.findClosestNodes(g, x, y, z, maxDist, excludeWater, zMode, zTolerance,
                            dirX, dirY, dirWeight, k)
    k = k or 6
    local out, dist = {}, {}
    if not g or g.count == 0 then return out, dist end

    local first = M.findClosestNode(g, x, y, z, maxDist, excludeWater, zMode, zTolerance,
        dirX, dirY, dirWeight)
    if first < 0 then return out, dist end
    out[1] = first
    dist[1] = sqrt((g.px[first] - x) ^ 2 + (g.py[first] - y) ^ 2)

    -- The rest by plain proximity within the same height band as the first
    -- pick, so the shortlist stays on one level rather than reaching for the
    -- deck above.
    local baseZ = g.pz[first]
    local zTol = zTolerance or 7.0
    local px, py, pz, flags, areaBase = g.px, g.py, g.pz, g.flags, g.areaBase
    local ax0 = floor((x - maxDist - M.WORLD_MIN) / M.AREA_SIZE)
    local ax1 = floor((x + maxDist - M.WORLD_MIN) / M.AREA_SIZE)
    local ay0 = floor((y - maxDist - M.WORLD_MIN) / M.AREA_SIZE)
    local ay1 = floor((y + maxDist - M.WORLD_MIN) / M.AREA_SIZE)
    if ax0 < 0 then ax0 = 0 end
    if ay0 < 0 then ay0 = 0 end
    if ax1 > 7 then ax1 = 7 end
    if ay1 > 7 then ay1 = 7 end
    local maxD2 = maxDist * maxDist

    for ay = ay0, ay1 do
        for ax = ax0, ax1 do
            local area = ay * 8 + ax
            for i = areaBase[area], areaBase[area + 1] - 1 do
                if i ~= first
                   and not (excludeWater and band(flags[i], M.FLAG_WATER) ~= 0)
                   and (zMode == 'flat' or abs(pz[i] - baseZ) <= zTol) then
                    local dx, dy = px[i] - x, py[i] - y
                    local d2 = dx * dx + dy * dy
                    if d2 < maxD2 then
                        local d = sqrt(d2)
                        -- insertion sort into the top-k
                        local at = #out + 1
                        for j = 2, #out do
                            if d < dist[j] then at = j break end
                        end
                        if at <= k then
                            table.insert(out, at, i)
                            table.insert(dist, at, d)
                            if #out > k then
                                table.remove(out)
                                table.remove(dist)
                            end
                        end
                    end
                end
            end
        end
    end
    return out, dist
end

-- Human-readable report used by /gpsdiag when something is wrong.
function M.diagnose()
    local lines = {}
    local dir, err = M.resolvePathsDir()
    if not dir then
        lines[#lines + 1] = 'path nodes: NOT FOUND - ' .. err
        lines[#lines + 1] = 'FastMap GPS needs loose NODES0..63.DAT. If this install keeps them'
        lines[#lines + 1] = 'inside gta3.img, extract data/Paths to the game folder.'
        return lines
    end
    lines[#lines + 1] = 'path nodes: ' .. dir
    local bad = 0
    for i = 0, M.NUM_AREAS - 1 do
        local h, herr = readHeader(nodeFile(dir, i))
        if not h then
            bad = bad + 1
            if bad <= 3 then lines[#lines + 1] = herr end
        end
    end
    lines[#lines + 1] = bad == 0 and 'all 64 files pass the layout check'
                                or (bad .. ' file(s) failed the layout check')
    return lines
end

return M
