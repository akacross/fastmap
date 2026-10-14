--[[
    fastmap.tiles - the map's detail levels, streamed a cell at a time.

    WHY. The overview (sa_map.dds, sa_map_hd.dds) is the whole 6000x6000 world
    in one 4096 px texture: 341 px for each cell of the 12x12 grid the renderer
    draws. The full map zooms to 1024 px a cell and the mini map past that, so
    up close every cell was blown up 2-4x and blurred. A bigger single texture
    cannot fix it: 8192 is as large as every card takes, it is still magnified
    at the top zooms, and it would sit in the game's 32-bit address space whole
    while you look at one street.

    So a cell the overview would magnify is drawn from a DETAIL LEVEL instead:
    its own small texture, read out of a pack (lib/fastmap/test/
    build_map_assets.py writes them) when it comes on screen and freed a while
    after it goes off. The overview stays underneath. It draws while a tile
    loads, when a pack is missing, off the edge of the map, and whenever the
    map is zoomed out far enough not to need anything better.

    LEVELS. A style can have several (the satellite map has 512 and 1024 px
    tiles). choose() takes the smallest level that is not magnified (MAG_MAX),
    but never one shrunk by more than MIN_MAX: the game draws
    ImGui without mipmapping (the DX9 backend never sets D3DSAMP_MIPFILTER, and
    what the HUD leaves behind is none), so a texture shrunk past about 2x
    shimmers as the map moves. Level 0 is the overview.

    A cell whose tile at the chosen level is not in yet draws the best level
    below it that is, so zooming in sharpens a cell in steps instead of
    flashing back to the blur.

    BUDGET. Tiles are DXT1, so a tile's bytes in the pack are what it costs in
    memory. BUDGET caps what is resident or on its way; to make room the least
    recently drawn tile that was not drawn last frame goes. A tile nothing has
    drawn for IDLE seconds goes anyway, so closing the full map gives its
    memory back. At most INFLIGHT reads run at once, nearest the middle of the
    view first, and akacross.textures still creates one texture per pump.

    RELEASE ONLY FROM pump(), which runs in the main loop. A tile drawn this
    frame is referenced by the draw list until the frame is presented.

    PACK FORMAT: see build_map_assets.py. Everything a pack claims is checked
    against the file before it is used. One that fails draws the overview and
    is looked at again every RECHECK seconds, as a missing one is.

    OPTIONAL PACKS (0.2.0). The packs are upgrades the player downloads from
    fastmap's settings, never fetched on their own: a missing one simply draws
    the overview. reset(key) drops a pack's tiles from the next pump() and has
    it looked at again, for a toggle switched, a pack just installed and one
    about to be removed. setup{fetch =} is still honoured for a caller that
    wants the old fetch-on-first-use.

    A RESET PACK'S TEXTURES OUTLIVE IT (0.2.1). Unlike an evicted tile - never
    one the last render drew - a reset pack's tiles may be in the last frame,
    and the overlay host paints a held frame again without the script
    re-rendering it (mimgui HOLD). Freeing them at once left that frame
    pointing at released textures: a use-after-free inside DXVK. So they are
    taken off every table at once (nothing draws them again) and parked in
    the graveyard, freed at the first pump after a render that followed the
    drop - that render's frame, without them, is the one on screen by then -
    or after GRAVE_TIMEOUT without one (a held frame never lasts that long;
    a map that is not shown has no frame at all).
]]

local textures = require('akacross.textures')

local M = { _VERSION = '0.2.1' }  -- 0.2.1: a reset pack's textures are freed only once no frame can draw them; 0.2.0: reset(key) - a pack dropped and looked at again (opt-in packs)

local GRID = 12
-- Overview texels per cell: 4096 / 12. build_map_assets.py writes the
-- overview at this size, and it is the same 4096 the atlas always was.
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

--- Whether the file at `path` is a complete, readable pack: true, or false
--- and why. For a download, before it is put where the map will read it.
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
            -- Looked at again like a missing one: a copy still being written
            -- reads as truncated. Said once per reason, not every RECHECK.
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
        fetch   = function(key)  optional: a pack is missing, go and get it
                  (once a session per pack; it is picked up when it lands).
                  fastmap passes none since 0.2.4: packs are downloaded only
                  when the player asks.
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
        -- one line per tile would bury the log; only trouble is worth a line
        -- ("texture loader: ..." is the loader choosing sync reads over lanes)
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
--- The level to draw a style at, for cells `cellPx` screen px wide. 0 is the
--- overview. Cheap: the render calls it once per map per frame.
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
        local tex = lr and loaded[lr.name]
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

--[[
    A pack's tiles released and the pack forgotten, so the next choose() asks
    resolve() again. From pump() only: a tile drawn this frame is still in the
    draw list. A read in flight is cancelled with its tile (loader:release),
    and its bytes come off the budget the way a scrolled-off one's do.
]]
local function dropPack(pack)
    for _, rec in pairs(pack.recs or {}) do
        -- A texture created for an in-flight tile is drawn by get() before the
        -- next pump calls it resident, so both kinds may be in the last frame.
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

--- The graveyard's textures whose last frame is gone: a render has happened
--- since the drop (its frame, without them, was presented before this pump),
--- or GRAVE_TIMEOUT passed without one.
local function buryGraveyard()
    for i = #graveyard, 1, -1 do
        local g = graveyard[i]
        if renderedSerial > g.serial or now - g.at > GRAVE_TIMEOUT then
            releaseTexture(g.tex)
            table.remove(graveyard, i)
        end
    end
end

--- Drop a pack's tiles and look at it again: a toggle switched, a pack just
--- installed (picked up at once instead of after RECHECK), or one about to be
--- removed (released first). Takes effect at the next pump().
function M.reset(key)
    resetQueue[key] = true
end

-- The least recently drawn tile that the last frame did not draw.
local function leastRecent()
    local victim
    for rec in pairs(resident) do
        if rec.drawn ~= serial and (not victim or rec.drawnAt < victim.drawnAt) then victim = rec end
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
        if not done and rec.want == serial then
            loader:want(rec.name, rec.prio)   -- the view moved: keep the order current
        end
        if done or loader.failed[rec.name] or rec.want ~= serial then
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
        if rec.want == serial and not resident[rec] and not inflight[rec] and not rec.failed then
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
