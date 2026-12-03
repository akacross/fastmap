--[[
    fastmap.tiles - the map's detail levels, streamed a cell at a time.

    The overview (sa_map.dds, sa_map_hd.dds) is the 6000x6000 world in one
    4096 px texture: 341 px per cell of the renderer's 12x12 grid, blurred
    2-4x up close. A cell the overview would magnify is drawn from a DETAIL
    LEVEL instead: its own small texture from a pack
    (lib/fastmap/test/build_map_assets.py), read when it comes on screen and
    freed a while after it goes off, with the overview underneath (while a
    tile loads, without a pack, off the map, zoomed out).

    choose() takes the smallest level not magnified (MAG_MAX), never one
    shrunk past MIN_MAX: ImGui's DX9 backend draws without mipmapping, so a
    texture shrunk past ~2x shimmers. Level 0 is the overview. A cell whose
    tile is not in yet draws the best loaded level below it.

    Budget: tiles are DXT1 (pack bytes = memory). BUDGET caps resident plus
    in-flight; the least recently drawn tile the last render did not draw
    goes first, and one undrawn for IDLE seconds goes anyway. At most
    INFLIGHT reads, nearest the view's middle first; one texture created per
    pump.

    Release only from pump() (main loop): a tile drawn this frame is in the
    draw list until presented. Wants are the last render's: a pump with no
    render since the one before (a held frame) keeps them, reads included.
    Everything a pack claims is checked against the file; a bad or missing
    pack draws the overview and is looked at again every RECHECK seconds.

    Packs are optional downloads; reset(key) drops a pack's tiles at the next
    pump() and re-checks it (a toggle, an install, a removal). A reset pack's
    textures may be in a frame the overlay host is still holding (mimgui
    HOLD), so they are parked in the graveyard and freed at the first pump
    after a render since the drop, or after GRAVE_TIMEOUT.
]]

local textures = require('akacross.textures')

local M = { _VERSION = '0.2.5' }

local GRID = 12
-- Overview texels per cell: 4096 / 12 (build_map_assets.py's overview size).
M.OVERVIEW_CELL = 4096 / GRID

local MAG_MAX = 1.0           -- a level is left behind as soon as it would be magnified
local MIN_MAX = 2.0           -- shrunk more than this, it shimmers without mipmaps
local RECHECK = 5             -- seconds between looks at a pack that was missing or bad
-- setup() can change these (the tests do)
local BUDGET = 48 * 1024 * 1024
local IDLE = 15               -- seconds
local INFLIGHT = 4
local GRAVE_TIMEOUT = 1.0     -- seconds a reset pack's textures wait if no render comes
local clock = os.clock

local logM = require('akacross.log')
local log = logM.scope('tiles')

-- state ----------------------------------------------------------------------
local styles = {}             -- style -> {levels = {pack, ...}}, packs smallest first
local byName = {}             -- tile name -> rec
local loaded = {}             -- tile name -> texture: the loader's table
local loader
local resolve, fetch          -- key -> path; key -> nil (start a download)

local serial = 0              -- stamps a render; pump() advances it
local now = 0                 -- clock() at the last pump
local usedBytes = 0           -- resident plus in flight
local resident, inflight, wants = {}, {}, {}
local inflightCount = 0
local queueScratch = {}
local fetchQueue = {}         -- pack keys to hand to fetch() from the next pump
local resetQueue = {}         -- pack keys to drop from the next pump (reset)
local graveyard = {}          -- {tex, serial, at}: a reset pack's textures, freed once no frame can draw them
local renderedSerial = -1     -- serial of the last render (choose() is called from it)
local imguiRef                -- for ReleaseTexture on the graveyard

-- pack -------------------------------------------------------------------------
local function u16(s, i)
    local a, b = s:byte(i, i + 1)
    return a + b * 256
end

local function u32(s, i)
    local a, b, c, d = s:byte(i, i + 3)
    return a + b * 256 + c * 65536 + d * 16777216
end

local function isPow2(n) return n > 0 and n % 1 == 0 and 2 ^ math.floor(math.log(n, 2) + 0.5) == n end

-- Reads and checks the header and index; nil, why on anything off.
local function readPack(path)
    local f = io.open(path, 'rb')
    if not f then return nil, 'missing' end
    local size = f:seek('end')
    f:seek('set', 0)
    local head = f:read(16)
    local function bad(why) f:close(); return nil, why end
    if not head or #head < 16 or head:sub(1, 4) ~= 'FMTP' then return bad('not a tile pack') end
    local version, grid = u16(head, 5), u16(head, 7)
    local tile, pad, count = u16(head, 9), u16(head, 11), u32(head, 13)
    if version ~= 1 then return bad(('version %d, this reads 1'):format(version)) end
    if grid ~= GRID or count ~= GRID * GRID then return bad(('a %dx%d grid'):format(grid, grid)) end
    if not isPow2(tile) or tile < 16 or tile > 4096 then return bad(('tile size %d'):format(tile)) end
    if pad * 4 >= tile then return bad(('border %d on %d px tiles'):format(pad, tile)) end
    local index = f:read(count * 8)
    f:close()
    if not index or #index < count * 8 then return nil, 'truncated index' end
    local first = 16 + count * 8
    local entries = {}
    for i = 1, count do
        local offset, length = u32(index, i * 8 - 7), u32(index, i * 8 - 3)
        if offset ~= 0 or length ~= 0 then
            if offset < first or length <= 128 or offset + length > size then
                return nil, ('tile %d lies outside the file (truncated download?)'):format(i - 1)
            end
            entries[i] = {offset = offset, size = length}
        end
    end
    return {tile = tile, pad = pad, entries = entries, size = size}
end

--- Whether `path` is a complete, readable pack: true, or false and why (a
--- download, before it is put where the map reads it).
function M.check(path)
    local info, why = readPack(path)
    return info ~= nil, why
end

local function openPack(pack)
    pack.checkedAt = now
    local path = resolve(pack.key)
    local info, why = nil, 'missing'
    if path then info, why = readPack(path) end
    if not info then
        if why == 'missing' then
            -- fetched from pump(), not from here: this runs inside a frame
            pack.state = 'missing'
            if fetch and not pack.fetched then
                pack.fetched = true
                fetchQueue[#fetchQueue + 1] = pack.key
            end
        else
            -- Re-checked like a missing one (a copy being written reads as
            -- truncated); said once per reason.
            pack.state = 'bad'
            if pack.why ~= why then
                log.warn('%s is unusable: %s; drawing the overview instead', tostring(path), why)
            end
            pack.why = why
        end
        return
    end
    pack.state, pack.path = 'ok', path
    pack.content = info.tile - 2 * info.pad
    pack.uv0, pack.uv1 = info.pad / info.tile, (info.tile - info.pad) / info.tile
    pack.recs = {}
    local n = 0
    for i, e in pairs(info.entries) do
        local rec = {name = pack.key .. ':' .. (i - 1), pack = pack, offset = e.offset, size = e.size,
                     drawn = -1, drawnAt = 0, want = -1, prio = 0}
        pack.recs[i] = rec
        byName[rec.name] = rec
        n = n + 1
    end
    log.info('%s: %d tiles of %d px (%.1f MB)', pack.key, n, info.tile, info.size / 1048576)
end

local function usable(pack)
    if pack.state == nil or (pack.state ~= 'ok' and now - pack.checkedAt >= RECHECK) then
        openPack(pack)
    end
    return pack.state == 'ok'
end

-- setup ------------------------------------------------------------------------
--[[
    M.setup{
        levels  = {map = {'mapTiles512'}, mapHD = {'mapHDTiles512', 'mapHDTiles1024'}},
                  per style, pack keys smallest tiles first
        resolve = function(key) -> path or nil
        fetch   = function(key)  optional: fetch a missing pack (once a session
                  per pack; picked up when it lands). fastmap passes none.
        imgui   = optional, akacross.mimgui by default
        budget, idle, inflight, clock = optional overrides, for tests
    }
]]
function M.setup(opts)
    resolve, fetch = opts.resolve, opts.fetch
    BUDGET = opts.budget or BUDGET
    IDLE = opts.idle or IDLE
    INFLIGHT = opts.inflight or INFLIGHT
    clock = opts.clock or clock
    for style, keys in pairs(opts.levels) do
        local levels = {}
        for i, key in ipairs(keys) do levels[i] = {key = key} end
        styles[style] = {levels = levels}
    end
    imguiRef = opts.imgui or require('akacross.mimgui')
    loader = textures.new{
        imgui = opts.imgui,
        textures = loaded,
        path = function(name)
            local rec = byName[name]
            if rec then return rec.pack.path, rec.offset, rec.size end
        end,
        exists = function() return true end,
        -- Only trouble is worth a line ("texture loader: ..." is the loader
        -- choosing sync reads over lanes).
        -- Tile bytes land in a reused FFI buffer, not a ~130 KB Lua string per
        -- tile on the game thread (akacross.textures `buffers`). false reverts.
        buffers = true,
        -- the per-tile "read ... ms" line is a trace: not built unless wanted
        traceOn = function() return log.enabled('trace') end,
        debug = function(message)
            if message:find('^texture loader:') then
                log.debug(message)
            elseif message:find('fail') then
                log.warn(message)
            else
                log.trace(message)
            end
        end,
    }
end

-- render side --------------------------------------------------------------------
--- The level to draw a style at for cells `cellPx` screen px wide (0 = the
--- overview). Once per map per frame.
function M.choose(style, cellPx)
    renderedSerial = serial   -- a render is under way: the graveyard counts on it
    local st = styles[style]
    if not st or cellPx <= M.OVERVIEW_CELL * MAG_MAX then return 0 end
    local best = 0
    for i, pack in ipairs(st.levels) do
        if usable(pack) then
            if pack.content > cellPx * MIN_MAX then break end
            best = i
            if pack.content * MAG_MAX >= cellPx then break end
        end
    end
    return best
end

--- The texture for cell (c, r) - column from the west, row from the north,
--- both 0-based - at `level`, or the best loaded level below it. Returns
--- texture, uvMin, uvMax (the same on both axes), or nil to draw the overview.
--- `priority` orders the loads: lower first.
function M.get(style, level, c, r, priority)
    local st = styles[style]
    if not st or level < 1 then return nil end
    local i = r * GRID + c + 1
    local pack = st.levels[level]
    local rec = pack and pack.state == 'ok' and pack.recs[i]
    if rec and not rec.failed then
        local tex = loaded[rec.name]
        if tex ~= nil then
            rec.drawn, rec.drawnAt = serial, now
            return tex, pack.uv0, pack.uv1
        end
        if rec.want ~= serial or priority < rec.prio then rec.prio = priority end
        rec.want = serial
        wants[rec] = true
    end
    for l = level - 1, 1, -1 do
        local lower = st.levels[l]
        local lr = lower.state == 'ok' and lower.recs[i]
        local tex = lr and loaded[lr.name] or nil
        if tex ~= nil then
            lr.drawn, lr.drawnAt = serial, now
            return tex, lower.uv0, lower.uv1
        end
    end
    return nil
end

-- main loop side -------------------------------------------------------------------
local function evict(rec)
    loader:release(rec.name)
    resident[rec] = nil
    usedBytes = usedBytes - rec.size
end

-- A pack's tiles released and the pack forgotten (the next choose() asks
-- resolve() again). From pump() only. An in-flight read is cancelled with its
-- tile and its bytes leave the budget.
local function dropPack(pack)
    for _, rec in pairs(pack.recs or {}) do
        -- A texture made for an in-flight tile can be drawn before the next pump
        -- calls it resident: both kinds may be in the last frame.
        local tex = loaded[rec.name]
        if tex ~= nil then
            loaded[rec.name] = nil          -- nothing hands it out again
            graveyard[#graveyard + 1] = {tex = tex, serial = serial, at = now}
        end
        loader:cancel(rec.name)             -- any read still queued or running
        loader.failed[rec.name] = nil
        if resident[rec] then
            resident[rec] = nil
            usedBytes = usedBytes - rec.size
        elseif inflight[rec] then
            inflight[rec] = nil
            inflightCount = inflightCount - 1
            usedBytes = usedBytes - rec.size
        end
        wants[rec] = nil
        byName[rec.name] = nil
    end
    pack.state, pack.recs, pack.path, pack.why, pack.fetched = nil, nil, nil, nil, nil
end

local function releaseTexture(tex)
    if type(imguiRef.ReleaseTexture) ~= 'function' then return end
    -- the game is closing: mimgui releases nothing then (its Abandon)
    if type(imguiRef.IsInitialized) == 'function' and not imguiRef.IsInitialized() then return end
    local ok, err = pcall(imguiRef.ReleaseTexture, tex)
    if not ok then log.warn('releasing a reset tile failed: %s', tostring(err)) end
end

--- The graveyard's textures whose last frame is gone: a render since the drop,
--- or GRAVE_TIMEOUT without one.
local function buryGraveyard()
    for i = #graveyard, 1, -1 do
        local g = graveyard[i]
        if renderedSerial > g.serial or now - g.at > GRAVE_TIMEOUT then
            releaseTexture(g.tex)
            table.remove(graveyard, i)
        end
    end
end

--- Drop a pack's tiles and look at it again (a toggle, a fresh install, a pack
--- about to be removed). At the next pump().
function M.reset(key)
    resetQueue[key] = true
end

-- The least recently drawn tile that the last render did not draw.
local function leastRecent()
    local victim
    for rec in pairs(resident) do
        if rec.drawn ~= renderedSerial and (not victim or rec.drawnAt < victim.drawnAt) then victim = rec end
    end
    return victim
end

local function byPriority(a, b) return a.prio < b.prio end

--- Once per frame from the main loop: settle finished reads, free what has
--- gone off screen, start the next reads, create at most one texture.
function M.pump()
    if not loader then return end
    now = clock()

    for k = #fetchQueue, 1, -1 do
        local key = table.remove(fetchQueue, k)
        local ok, err = pcall(fetch, key)
        if not ok then log.error('fetching %s: %s', key, tostring(err)) end
    end

    if graveyard[1] then buryGraveyard() end

    if next(resetQueue) then
        for _, st in pairs(styles) do
            for _, pack in ipairs(st.levels) do
                if resetQueue[pack.key] then dropPack(pack) end
            end
        end
        for key in pairs(resetQueue) do resetQueue[key] = nil end
    end

    for rec in pairs(inflight) do
        local done = loaded[rec.name] ~= nil
        if not done and rec.want == renderedSerial then
            loader:want(rec.name, rec.prio)   -- the view moved: keep the order current
        end
        if done or loader.failed[rec.name] or rec.want ~= renderedSerial then
            inflight[rec] = nil
            inflightCount = inflightCount - 1
            if done then
                resident[rec] = true
                rec.drawnAt = now      -- its idle clock starts when it lands
            else
                usedBytes = usedBytes - rec.size
                if loader.failed[rec.name] then
                    rec.failed = true
                else
                    loader:cancel(rec.name)   -- scrolled off before it arrived
                end
            end
        end
    end

    for rec in pairs(resident) do
        if now - rec.drawnAt > IDLE then evict(rec) end
    end

    local list = queueScratch
    for k = #list, 1, -1 do list[k] = nil end
    for rec in pairs(wants) do
        wants[rec] = nil
        if rec.want == renderedSerial and not resident[rec] and not inflight[rec] and not rec.failed then
            list[#list + 1] = rec
        end
    end
    table.sort(list, byPriority)
    for _, rec in ipairs(list) do
        if inflightCount >= INFLIGHT then break end
        while usedBytes + rec.size > BUDGET do
            local victim = leastRecent()
            if not victim then break end
            evict(victim)
        end
        if usedBytes + rec.size > BUDGET then break end
        usedBytes = usedBytes + rec.size
        inflight[rec] = true
        inflightCount = inflightCount + 1
        loader:want(rec.name, rec.prio)
    end

    loader:pump()
    serial = serial + 1
end

--- For tests and the log: what is loaded and what it costs.
function M.stats()
    local n = 0
    for _ in pairs(resident) do n = n + 1 end
    return {resident = n, inflight = inflightCount, bytes = usedBytes, budget = BUDGET, graveyard = #graveyard}
end

return M
