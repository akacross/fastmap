--[[
    akacross.claims - deterministic ownership of a contested resource across
    separate MoonLoader scripts.

    THE PROBLEM
    -----------
    Every MoonLoader script runs in its own Lua state, so two scripts that both
    know how to draw the speedometer, bind VK_M, or write the gearbox handling
    pointer will each do it. There is no shared table to coordinate through and
    no leader to elect. During an extraction this is guaranteed: the standalone
    mod and the autobind copy it was extracted from are loaded at the same time
    on purpose, so the new one can be verified before the old one is deleted.

    THE APPROACH
    ------------
    Ownership is DERIVED, never negotiated. Each participant publishes what it
    claims; every state then computes the same total order from the same
    visible inputs and reaches the same answer independently. Nobody asks
    anybody for permission, and there is no handshake to get stuck in.

    This is the same property akacross.cursor relies on - re-derive from the
    live set rather than tracking edges - applied to durable resources instead
    of per-frame ones.

    LIVENESS IS FREE AND EXACT
    --------------------------
    script.find(name) is synchronous and always current, so a crashed or
    unloaded script's registry entry is ignored the moment it stops existing.
    There is no lease, no heartbeat and no timeout to tune - the failure mode
    those exist to handle cannot occur here.

    RESOLUTION
    ----------
    For a claim C, among the LIVE scripts claiming C:
      1. drop any script X that a live claimant Y lists in Y.supersedes
      2. of what remains, highest priority wins
      3. ties break on script name, ascending
    Steps 2 and 3 are total and data-only, so every state agrees.

    USAGE
    -----
        local claims = require('akacross.claims')

        -- in the extracted mod
        claims.setup{script = 'driving', supersedes = {'autobind'}}
        claims.claim('gearbox.control')
        claims.claim('speedo.render')

        -- in autobind, which claims the same things at default priority
        claims.setup{script = 'autobind'}
        claims.claim('gearbox.control')
        if claims.owns('gearbox.control') then gearbox.tick() end

    autobind loses because `driving` supersedes it, and autobind's copy goes
    quiet with no code deleted and no flag to remember to flip back.

    DEGRADATION
    -----------
    If the registry cannot be read or written - read-only disk, missing JSON
    codec, no MoonLoader natives - every claim resolves to owned. A mod that
    cannot coordinate must still work alone, and the alternative (defaulting to
    NOT owned) would silently disable a mod that is the only one running.
]]

local claims = {}
claims._VERSION = '0.1.0'

local DEFAULT_PRIORITY = 0

local state = {
    script = nil,        -- our script name
    priority = DEFAULT_PRIORITY,
    supersedes = {},     -- set: script name -> true
    mine = {},           -- set: claim name -> true
    file = nil,
    encode = nil,
    decode = nil,
    find = nil,          -- script.find, injectable for testing
    log = print,
    registry = nil,      -- cached parse of the file
    ownerCache = {},     -- claim -> resolved owner name (or false)
    degraded = false,    -- true when the registry is unusable
}

local function toSet(list)
    local set = {}
    for _, v in ipairs(list or {}) do set[v] = true end
    return set
end

--[[
    setup(cfg) -> claims

    cfg.script      our script name; defaults to thisScript().name
    cfg.supersedes  list of script names this one replaces
    cfg.priority    integer, higher wins; defaults to 0
    cfg.file        registry path; defaults to config/akacross/claims.json
    cfg.encodeJson / cfg.decodeJson   default to the MoonLoader globals
    cfg.find        defaults to script.find
    cfg.log         defaults to print
]]
function claims.setup(cfg)
    cfg = cfg or {}

    state.script = cfg.script
    if not state.script then
        local ok, s = pcall(thisScript)
        state.script = (ok and s and s.name) or nil
    end

    state.priority = cfg.priority or DEFAULT_PRIORITY
    state.supersedes = toSet(cfg.supersedes)
    state.mine = {}
    state.log = cfg.log or print
    state.encode = cfg.encodeJson or rawget(_G, 'encodeJson')
    state.decode = cfg.decodeJson or rawget(_G, 'decodeJson')
    state.find = cfg.find or (rawget(_G, 'script') and rawget(_G, 'script').find)

    if cfg.file then
        state.file = cfg.file
    else
        local ok, wd = pcall(getWorkingDirectory)
        state.file = ok and (wd .. '\\config\\akacross\\claims.json') or nil
        if ok and doesDirectoryExist and not doesDirectoryExist(wd .. '\\config\\akacross\\') then
            pcall(createDirectory, wd .. '\\config\\akacross\\')
        end
    end

    state.degraded = not (state.file and state.encode and state.decode)
    if state.degraded then
        state.log('akacross.claims: registry unavailable, running unarbitrated (every claim owned)')
    end

    claims.refresh()
    return claims
end

local function readRegistry()
    if state.registry then return state.registry end
    if state.degraded then state.registry = {}; return state.registry end

    local file = io.open(state.file, 'r')
    if not file then state.registry = {}; return state.registry end
    local content = file:read('*a')
    file:close()
    if not content or content:find('^%s*$') then state.registry = {}; return state.registry end

    local ok, data = pcall(state.decode, content)
    state.registry = (ok and type(data) == 'table') and data or {}
    return state.registry
end

--[[
    Publish our own entry. Read-modify-write of the whole file: entries are
    keyed by script name and each script only ever writes its own, so the worst
    a concurrent write can do is drop an entry that its owner republishes on
    its next publish() - claims are declared at load, not in a hot loop.
]]
local function publish()
    if state.degraded or not state.script then return end

    local reg = readRegistry()
    local list = {}
    for name in pairs(state.mine) do list[#list + 1] = name end
    table.sort(list)

    local sup = {}
    for name in pairs(state.supersedes) do sup[#sup + 1] = name end
    table.sort(sup)

    reg[state.script] = {priority = state.priority, supersedes = sup, claims = list}

    local ok, encoded = pcall(state.encode, reg)
    if not ok then
        state.log('akacross.claims: could not encode registry: ' .. tostring(encoded))
        return
    end
    local file = io.open(state.file, 'w')
    if not file then
        state.log('akacross.claims: could not write ' .. tostring(state.file))
        return
    end
    file:write(encoded)
    file:close()
end

-- refresh() -> claims. Drop every cache. Wire to onScriptLoad/onScriptTerminate.
function claims.refresh()
    state.registry = nil
    state.ownerCache = {}
    return claims
end

-- live(scriptName) -> bool. Our own name is always live.
function claims.live(name)
    if not name then return false end
    if name == state.script then return true end
    if not state.find then return false end
    local ok, found = pcall(state.find, name)
    return ok and found ~= nil
end

--[[
    claim(name, ...) -> claims

    Declare that this script can own `name`. Declaring is not owning: ask
    owns() for that. Republishes immediately so a mod loading later sees us.
]]
function claims.claim(name, ...)
    if type(name) == 'table' then
        for _, n in ipairs(name) do state.mine[n] = true end
    else
        state.mine[name] = true
        for _, n in ipairs({...}) do state.mine[n] = true end
    end
    claims.refresh()
    publish()
    return claims
end

function claims.release(name)
    state.mine[name] = nil
    claims.refresh()
    publish()
    return claims
end

--[[
    owner(claimName) -> scriptName or nil

    The resolution described at the top. Cached until refresh().
]]
function claims.owner(claimName)
    local cached = state.ownerCache[claimName]
    if cached ~= nil then return cached or nil end

    if state.degraded then
        local answer = state.mine[claimName] and state.script or nil
        state.ownerCache[claimName] = answer or false
        return answer
    end

    local reg = readRegistry()

    -- our own in-memory claims are authoritative for us, even if the file is
    -- stale (another script may have clobbered our entry mid-write)
    local candidates = {}
    if state.mine[claimName] and state.script then
        candidates[state.script] = {priority = state.priority, supersedes = state.supersedes}
    end

    for name, entry in pairs(reg) do
        if name ~= state.script and type(entry) == 'table' and claims.live(name) then
            for _, c in ipairs(entry.claims or {}) do
                if c == claimName then
                    candidates[name] = {
                        priority = tonumber(entry.priority) or DEFAULT_PRIORITY,
                        supersedes = toSet(entry.supersedes),
                    }
                    break
                end
            end
        end
    end

    -- 1. drop anything a live candidate supersedes
    local superseded = {}
    for _, info in pairs(candidates) do
        for name in pairs(info.supersedes) do superseded[name] = true end
    end

    -- 2/3. highest priority, ties on name ascending
    local best, bestInfo = nil, nil
    for name, info in pairs(candidates) do
        if not superseded[name] then
            if not best
                or info.priority > bestInfo.priority
                or (info.priority == bestInfo.priority and name < best) then
                best, bestInfo = name, info
            end
        end
    end

    state.ownerCache[claimName] = best or false
    return best
end

-- owns(claimName) -> bool. The question callers actually ask.
function claims.owns(claimName)
    if not state.script then return true end
    return claims.owner(claimName) == state.script
end

--[[
    deferring(claimName) -> scriptName or nil

    Who took this from us, for logging. nil when we own it or never claimed it.
]]
function claims.deferring(claimName)
    if not state.mine[claimName] then return nil end
    local owner = claims.owner(claimName)
    if owner and owner ~= state.script then return owner end
    return nil
end

-- Remove our entry entirely. Wire to onExitScript / onScriptTerminate.
function claims.shutdown()
    if state.degraded or not state.script then return end
    local reg = readRegistry()
    reg[state.script] = nil
    local ok, encoded = pcall(state.encode, reg)
    if not ok then return end
    local file = io.open(state.file, 'w')
    if not file then return end
    file:write(encoded)
    file:close()
    claims.refresh()
end

-- Introspection, for a diagnostic command.
function claims.dump()
    local out = {}
    for name in pairs(state.mine) do
        out[#out + 1] = {claim = name, owner = claims.owner(name), mine = claims.owns(name)}
    end
    table.sort(out, function(a, b) return a.claim < b.claim end)
    return out, state.degraded
end

return claims
