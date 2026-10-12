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

    LIVENESS IS DIRECT, WITH A CALLER-CHOSEN BOUND
    --------------------------
    script.find(name) is synchronous. A crashed or unloaded script's registry
    entry is ignored after the next claims.refresh(); callers choose that bound
    (normally two seconds) rather than paying for a disk read on every query.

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
    If the registry or liveness probe is unavailable - unreadable disk, corrupt
    JSON, missing codec, no MoonLoader natives - every local claim resolves to
    owned. A mod that cannot coordinate must still work alone, and the
    alternative (defaulting to NOT owned) would silently disable it.
]]

local claims = {}
claims._VERSION = '0.3.0'  -- 0.3.0: join{} - the CO-1 lines every mod carried, once
-- The default for this library's `log` option: the script's logger
-- (akacross.log, level read from each line's words), or print without it.
local DEFAULT_LOG do
    local ok, logM = pcall(require, 'akacross.log')
    DEFAULT_LOG = (ok and type(logM) == 'table' and logM.scope) and logM.scope('claims').line or print
end

local DEFAULT_PRIORITY = 0

local function runtimeGlobal(name)
    local ok, value = pcall(function() return _G[name] end)
    if ok then return value end
end

local function defaultRegistryPath()
    local getWorkingDirectory = runtimeGlobal('getWorkingDirectory')
    if type(getWorkingDirectory) ~= 'function' then return nil end
    local ok, workingDirectory = pcall(getWorkingDirectory)
    if not ok or type(workingDirectory) ~= 'string' or workingDirectory == '' then return nil end

    local separator = type(package.config) == 'string' and package.config:sub(1, 1)
    if separator ~= '/' and separator ~= '\\' then
        separator = workingDirectory:find('/', 1, true) and '/' or '\\'
    end
    local root = workingDirectory:gsub('[/\\]+$', '')
    local configDir = root .. separator .. 'config'
    local registryDir = configDir .. separator .. 'akacross'

    local function ensureDirectory(path)
        local exists = runtimeGlobal('doesDirectoryExist')
        if type(exists) == 'function' then
            local checked, present = pcall(exists, path)
            if checked and present then return end
        end

        local create = runtimeGlobal('createDirectory')
        if type(create) == 'function' then pcall(create, path) end

        local lfsOk, lfs = pcall(require, 'lfs')
        if lfsOk and type(lfs.mkdir) == 'function' then
            pcall(lfs.mkdir, path:gsub('\\', '/'))
        end
    end

    ensureDirectory(configDir)
    ensureDirectory(registryDir)
    return registryDir .. separator .. 'claims.json'
end

local function openRegistryFile(path, mode)
    if type(path) ~= 'string' then return nil end
    local separator = type(package.config) == 'string' and package.config:sub(1, 1)
    local normalized = separator == '/' and path:gsub('\\', '/') or path
    local file, err = io.open(normalized, mode)
    if file then return file end
    if separator ~= '/' then
        local alternate = path:gsub('/', '\\')
        if alternate ~= path then return io.open(alternate, mode) end
    end
    return nil, err
end

local state = {
    script = nil,        -- our script name
    priority = DEFAULT_PRIORITY,
    supersedes = {},     -- set: script name -> true
    mine = {},           -- set: claim name -> true
    file = nil,
    encode = nil,
    decode = nil,
    find = nil,          -- script.find, injectable for testing
    log = DEFAULT_LOG,
    registry = nil,      -- cached parse of the file
    ownerCache = {},     -- claim -> resolved owner name (or false)
    degraded = false,    -- true when the registry is unusable
}

local publish
local currentEntry
local entryMatches

local function toSet(list)
    local set = {}
    for _, v in ipairs(list or {}) do set[v] = true end
    return set
end

local function degrade(reason)
    if state.degraded then return end
    state.degraded = true
    state.log('akacross.claims: ' .. reason .. '; running unarbitrated (every claim owned)')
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

    Repeated setup calls for the same script merge their options and preserve
    claims. This lets independent helpers in one MoonLoader script share the
    registry without resetting each other's priority or claim set.
]]
function claims.setup(cfg)
    cfg = cfg or {}

    local scriptName = cfg.script or state.script
    if not scriptName then
        local thisScript = runtimeGlobal('thisScript')
        if type(thisScript) == 'function' then
            local ok, current = pcall(thisScript)
            scriptName = ok and current and current.name or nil
        end
    end
    local sameScript = scriptName ~= nil and scriptName == state.script
    if not sameScript then
        state.mine = {}
        state.priority = DEFAULT_PRIORITY
        state.supersedes = {}
    end
    state.script = scriptName

    if cfg.priority ~= nil then
        state.priority = tonumber(cfg.priority) or DEFAULT_PRIORITY
    end
    if cfg.supersedes ~= nil then state.supersedes = toSet(cfg.supersedes) end
    state.log = cfg.log or (sameScript and state.log) or DEFAULT_LOG

    local runtimeScript = runtimeGlobal('script')
    if cfg.encodeJson ~= nil then
        state.encode = cfg.encodeJson
    else
        state.encode = runtimeGlobal('encodeJson') or (sameScript and state.encode)
    end
    if cfg.decodeJson ~= nil then
        state.decode = cfg.decodeJson
    else
        state.decode = runtimeGlobal('decodeJson') or (sameScript and state.decode)
    end
    if cfg.find ~= nil then
        state.find = cfg.find
    else
        local ok, find = pcall(function() return runtimeScript and runtimeScript.find end)
        state.find = (ok and find) or (sameScript and state.find)
    end

    if cfg.file ~= nil then
        state.file = cfg.file
    elseif not sameScript or not state.file then
        state.file = defaultRegistryPath()
    end

    state.degraded = not (state.file and type(state.encode) == 'function'
        and type(state.decode) == 'function' and type(state.find) == 'function')
    if state.degraded then
        state.log('akacross.claims: registry or liveness probe unavailable, running unarbitrated (every claim owned)')
    end

    claims.refresh()
    return claims
end

local function readRegistryFromDisk()
    if state.degraded then return {} end
    local file, openError = openRegistryFile(state.file, 'r')
    if not file then
        local message = tostring(openError or ''):lower()
        local missing = message:find('no such file', 1, true)
            or message:find('cannot find the file', 1, true)
            or message:find('cannot find the path', 1, true)
        if not missing then degrade('registry cannot be read: ' .. tostring(openError)) end
        return {}
    end
    local content = file:read('*a')
    file:close()
    if not content or content:find('^%s*$') then return {} end

    local ok, data = pcall(state.decode, content)
    if ok and type(data) == 'table' then return data end
    degrade('registry could not be decoded: ' .. tostring(data))
    return {}
end

local function readRegistry()
    if state.registry then return state.registry end
    state.registry = readRegistryFromDisk()
    return state.registry
end

--[[
    Publish our own entry. Read-modify-write of the whole file: entries are
    keyed by script name and each script only ever writes its own, so the worst
    a concurrent write can do is drop an entry that its owner republishes on
    its next publish() - claims are declared at load, not in a hot loop.
]]
publish = function()
    if state.degraded or not state.script then return false end

    -- Every mutation merges against disk, not a per-script cached snapshot:
    -- shutdown/release must not erase a participant that published later.
    local reg = readRegistryFromDisk()
    if state.degraded then return false end
    reg[state.script] = currentEntry()

    local ok, encoded = pcall(state.encode, reg)
    if not ok then
        state.log('akacross.claims: could not encode registry: ' .. tostring(encoded))
        return
    end
    local file = openRegistryFile(state.file, 'w')
    if not file then
        degrade('registry cannot be written: ' .. tostring(state.file))
        return false
    end
    local writeOk, writeResult, writeErr = pcall(function() return file:write(encoded) end)
    local closeOk, closeResult, closeErr = pcall(function() return file:close() end)
    if not writeOk or not writeResult or not closeOk or not closeResult then
        degrade('registry write failed: '
            .. tostring(writeErr or closeErr or writeResult or closeResult))
        return false
    end
    state.registry = reg
    return true
end

local function sortedSet(set)
    local list = {}
    for name in pairs(set) do list[#list + 1] = name end
    table.sort(list)
    return list
end

currentEntry = function()
    return {
        priority = state.priority,
        supersedes = sortedSet(state.supersedes),
        claims = sortedSet(state.mine),
    }
end

entryMatches = function(entry, expected)
    if type(entry) ~= 'table' or tonumber(entry.priority) ~= expected.priority then
        return false
    end
    for _, key in ipairs({'supersedes', 'claims'}) do
        local actual, wanted = entry[key], expected[key]
        if type(actual) ~= 'table' or #actual ~= #wanted then return false end
        for i = 1, #wanted do
            if actual[i] ~= wanted[i] then return false end
        end
    end
    return true
end

--- refresh() -> claims. Re-read the registry and restore our row if it drifted.
function claims.refresh()
    state.registry = nil
    state.ownerCache = {}
    if state.degraded or not state.script then return claims end

    local reg = readRegistry()
    if not entryMatches(reg[state.script], currentEntry()) then publish() end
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
    return claims
end

function claims.release(name)
    state.mine[name] = nil
    claims.refresh()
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
    local reg = readRegistryFromDisk()
    if state.degraded then return end
    reg[state.script] = nil
    local ok, encoded = pcall(state.encode, reg)
    if not ok then
        degrade('registry could not be encoded during shutdown: ' .. tostring(encoded))
        return
    end
    local file = openRegistryFile(state.file, 'w')
    if not file then
        degrade('registry cannot be written during shutdown: ' .. tostring(state.file))
        return
    end
    local writeOk, writeResult, writeErr = pcall(function() return file:write(encoded) end)
    local closeOk, closeResult, closeErr = pcall(function() return file:close() end)
    if not writeOk or not writeResult or not closeOk or not closeResult then
        degrade('registry shutdown write failed: '
            .. tostring(writeErr or closeErr or writeResult or closeResult))
        return
    end
    state.registry = reg
    state.ownerCache = {}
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

-- ---------------------------------------------------------------------------
-- join (0.3.0) - the CO-1 half of an entry, once
-- ---------------------------------------------------------------------------
--[[
    Every mod that claims something carried the same lines and they had
    drifted: an owns() wrapper copied into each entry, a refresh once at
    startup in one, every two seconds in another and inside an unrelated
    function in a third, onScriptLoad hooked by some and not others, and a
    `claimsM and claimsM.setup` guard in the mods that loaded claims as an
    optional dependency. Now:

        local claimSet = claimsM.join{script = scriptName, supersedes = {'autobind'},
                                      claims = {'gearbox.control', 'speedo.render'}, log = log}
        if claimSet:owns('gearbox.control') then ... end
        claimSet:want('badge.render', Badge.Enable[0])   -- a claim that follows a toggle
        claimSet:tick()                                  -- main loop: refresh every 2 s
        function onScriptLoad() claimSet:loaded() end    -- another script came up
        claimSet:shutdown()                              -- onScriptTerminate

    The degradation is the module's own: an unreadable registry resolves every
    local claim to owned, so a mod that cannot coordinate still works alone.
]]
local REFRESH_EVERY = 2.0
local Set = {}
Set.__index = Set

--- join{script, supersedes, priority, claims, log} -> the mod's claim set.
function claims.join(cfg)
    cfg = cfg or {}
    claims.setup{script = cfg.script, supersedes = cfg.supersedes, priority = cfg.priority, log = cfg.log and cfg.log.line}
    local s = setmetatable({wanted = {}, last = -math.huge, log = cfg.log}, Set)
    for _, name in ipairs(cfg.claims or {}) do
        claims.claim(name)
        s.wanted[name] = true
        local taken = claims.deferring(name)
        if taken and s.log and s.log.info then s.log.info('%s owns %s; standing down', taken, name) end
    end
    return s
end

--- Do we own `name`? True when the registry cannot be read (degraded).
function Set:owns(name)
    local ok, result = pcall(claims.owns, name)
    if not ok then return true end
    return result and true or false
end

--- The script that owns `name` when it is not us, or nil.
function Set:deferring(name) return claims.deferring(name) end

--- Who owns `name` now (us included), or nil when nobody claims it - a
--- resource whose claim is free is the caller's to restore.
function Set:owner(name)
    local ok, result = pcall(claims.owner, name)
    return ok and result or nil
end

--- Claim `name` while `on`, release it otherwise (a claim that follows a
--- setting: badge.render while the badge is enabled). Cheap to call per tick.
function Set:want(name, on)
    on = on and true or false
    if (self.wanted[name] or false) == on then return end
    self.wanted[name] = on
    if on then claims.claim(name) else claims.release(name) end
end

--- Main loop: re-read the registry every two seconds (a file read), so a mod
--- loaded or unloaded mid-session takes or hands back its claims promptly.
function Set:tick()
    local now = os.clock()
    if now - self.last < REFRESH_EVERY then return end
    self.last = now
    pcall(claims.refresh)
end

--- onScriptLoad: another script came up, look now rather than in two seconds.
function Set:loaded()
    self.last = os.clock()
    pcall(claims.refresh)
end

--- onScriptTerminate: drop our registry row rather than leave a dead claimant.
function Set:shutdown() pcall(claims.shutdown) end

return claims
