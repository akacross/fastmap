--[[
    akacross.config - per-mod namespaced config sets.

    WHY THIS EXISTS
    ---------------
    autobind's config layer (autobind.core) is three hand-maintained lists of
    the same 18 names - one to load, one to save, one to reset - plus a fourth
    that clears list-valued configs before a load. Adding a config means editing
    four places, and forgetting one is silent: the b49 note in the entry records
    exactly that (gearbox.json and speedo.json "would silently never persist"
    on an install whose core was one version behind).

    A mod split out of autobind needs the same machinery over its own directory.
    Rather than copy the lists, this registers each config once and derives all
    four operations from the registry.

    Built on carbJsonConfig (cjc), which is what already persists these tables:
    it handles cdata (the `new.bool`/`new.float` config fields are cdata, not
    Lua values) and attaches the __call metamethod that makes `Gearbox()` save
    and `Gearbox("reset")` reset. This module owns namespacing, directory
    creation and the registry; cjc still owns the file format.

    USAGE
    -----
        local config = require('akacross.config')

        local cfg = config.open('driving')      -- config/driving/

        cfg:register('gearbox', Gearbox)
        cfg:register('speedo',  Speedo, {clear = function(t) t.List = {} end})

        cfg:load()              -- every registered config, clear hooks first
        cfg:save()              -- every registered config
        cfg:save('gearbox')     -- just one
        cfg:reset()             -- back to the defaults captured at register time

    DIRTY SAVE (0.3.0)
    ------------------
        cfg:autosave{quiet = 2000}   -- opt in, once
        cfg:poll(now)                -- about once a second from the main loop
        cfg:flush()                  -- on unload: write anything still pending

    poll() compares what a save WOULD write (cjc.encode) with what was last
    loaded or saved, and saves an entry `quiet` ms after it stops changing. So
    every edit path - a control, a hotkey, drag and drop, a value the mod sets
    itself - is persisted without each one remembering to mark itself dirty, a
    slider drag is one write when it settles, and an untouched config is never
    written at all. An entry whose load failed is never autosaved: cjc refuses,
    and the file the user may still repair stays as it is. register(name, t,
    {autosave = false}) keeps an entry out of polling (a large or high-churn
    table the mod saves on its own schedule).

    ORDERING
    --------
    register() must be called while the table still holds its DEFAULTS. cjc
    snapshots them on first load to implement reset, so a table mutated before
    load() would have the mutation baked in as its "default" forever.

    SCHEMA (0.4.0)
    --------------
        cfg:register('settings', Settings, {schema = {version = 1}})

    One layout-versioning and repair pass for every mod, moved here out of
    keybinds so no entry carries its own copy. On load, for each entry that
    declares a schema:

        no file              written fresh at `version`
        layout == version    repair only
        wipeBelow <= layout < version
                             migrations[layout], [layout + 1], ... upgrade the
                             table IN PLACE one step each, then repair; a step
                             is fn(table, raw) - a RENAMED key never loads
                             (cjc fills only keys the table has), so its value
                             is read from the raw text. A
                             missing step 0 is the identity: a file written
                             before the mod declared a schema IS layout 1.
        layout < wipeBelow   too old to read: backed up, reset to defaults
        layout > version     written by a newer release: backed up, reset

    The layout is read from the file's raw bytes, never the merged table: in
    the file itself under `inFile` (keybinds' `"schema": 1`), or else from
    <dir>/layouts.txt, which keeps retrofitted tables free of a stray key that
    a pairs() loop would trip over. A backup is the file as it was, kept as
    <name>.schema<N>.json; each wipe adds a note for the mod to show once
    (cfg:notes()).

    REPAIR is what every load gets for free: the registered DEFAULTS are the
    spec. A value of the wrong type (a string where a number was, a table
    where a bool[1] was) goes back to its default - into the ORIGINAL object,
    since windows and widgets hold references to cdata and sub-tables - and a
    NaN goes back to its default too. Records (tables with string keys) are
    walked; lists and empty tables are user data and only type-checked. Keys
    the defaults do not have are kept. Then:

        ranges  = {['uiScale'] = {0.5, 2.0}, ['Sub.size'] = {8, 64}}
                  clamp a number or a numeric cdata cell to what the UI can set
        fields  = {...}   instead of repair: rebuild the table from declared
                  field specs (config.conformFields), dropping anything else
        conform = function(t) ... end   the mod's own last word
        reset   = function(t) ... end   what a wipe does (default: defaults)
]]

local config = {}
config._VERSION = '0.5.0'  -- 0.5.0: poll() finds changes by walking, not encoding; 0.4.1: a migration step gets the raw file text too (a renamed key never loads)
-- The default for this library's `log` option: the script's logger
-- (akacross.log, level read from each line's words), or print without it.
local DEFAULT_LOG do
    local ok, logM = pcall(require, 'akacross.log')
    DEFAULT_LOG = (ok and type(logM) == 'table' and logM.scope) and logM.scope('config').line or print
end

local cjc = require('akacross.carbJsonConfig')  -- the fork; see its header
local okFfi, ffi = pcall(require, 'ffi')
if not okFfi then ffi = nil end

-- io.open rather than doesFileExist: the question is only "is there a file to
-- merge from", which needs no MoonLoader native, and this keeps the module
-- loadable (and testable) outside the game.
--
-- Paths here are built Windows-style with backslashes, which io.open cannot
-- resolve on a Linux host (a moondev harness, or these tests). cjc normalizes
-- internally via its pathFixer, so a check that did not would silently
-- disagree with the load that follows it - reporting "no file" for a file cjc
-- then reads happily. Try both spellings.
--- Raw text of a config file, or nil when it does not exist. Same dual-path
--- handling as fileExists: these paths are Windows-style and a Linux host
--- cannot open them without normalising.
local function readFile(path)
    local f = io.open(path, 'r')
    if not f then f = io.open((path:gsub('\\', '/')), 'r') end
    if not f then return nil end
    local content = f:read('*a')
    f:close()
    return content
end

local function fileExists(path)
    local f = io.open(path, 'r')
    if not f then f = io.open((path:gsub('\\', '/')), 'r') end
    if f then f:close() return true end
    return false
end

local function readBinary(path)
    local f = io.open(path, 'rb')
    if not f then f = io.open((path:gsub('\\', '/')), 'rb') end
    if not f then return nil end
    local content = f:read('*a')
    f:close()
    return content
end

local function writeBinary(path, content)
    local f = io.open(path, 'wb')
    if not f then f = io.open((path:gsub('\\', '/')), 'wb') end
    if not f then return false end
    f:write(content)
    f:close()
    return true
end

-- Copy named files only when the destination is absent. This is the common
-- first-run migration used by mods extracted from autobind: source files stay
-- untouched, empty files are ignored, and later user edits are never replaced.
function config.copyMissing(opts)
    assert(type(opts) == 'table' and opts.from and opts.to and opts.files,
        'akacross.config.copyMissing: from, to and files are required')
    local exists = opts.exists or fileExists
    local read = opts.read or readBinary
    local write = opts.write or writeBinary
    local copied = {}

    for _, name in ipairs(opts.files) do
        local source, target = opts.from .. name, opts.to .. name
        if not exists(target) then
            local content = read(source)
            if content and #content > 0 and write(target, content) then
                copied[#copied + 1] = name
                if opts.onCopy then opts.onCopy(name, source, target) end
            end
        end
    end
    return copied
end

local Set = {}
Set.__index = Set

--[[
    open(namespace, opts) -> set

    namespace  directory under config/, e.g. 'driving' -> config/driving/
    opts.dir   override the whole directory instead (absolute, trailing sep)
    opts.log   defaults to print

    The directory is created eagerly: cjc writes defaults on first load, and
    io.open in write mode does not create missing directories.
]]
function config.open(namespace, opts)
    opts = opts or {}
    local dir = opts.dir
    if not dir then
        assert(type(namespace) == 'string' and #namespace > 0,
            'akacross.config: namespace required')
        dir = getWorkingDirectory() .. '\\config\\' .. namespace .. '\\'
    end
    if not doesDirectoryExist(dir) then createDirectory(dir) end

    return setmetatable({
        namespace = namespace,
        dir = dir,
        log = opts.log or DEFAULT_LOG,
        order = {},     -- registration order, so load/save are deterministic
        entries = {},   -- name -> {table =, clear =, loaded =}
    }, Set)
end

--[[
    register(name, tbl, opts) -> set  (chainable)

    opts.clear  clear(tbl, rawFileContent) - called before load() for configs
                holding lists that must not merge with what is already in
                memory. Only runs when the file EXISTS, and receives the file's
                raw text so it can clear ONLY the entries the file will restore
                - see load().
    opts.file   override the filename (defaults to <name>.json)
    opts.autosave  false keeps the entry out of poll()
    opts.schema    layout version, migrations, ranges ... (see SCHEMA above);
                   false for a legacy file that is only read once to import it
]]
function Set:register(name, tbl, opts)
    assert(type(name) == 'string' and #name > 0, 'akacross.config: name required')
    assert(type(tbl) == 'table', 'akacross.config: ' .. name .. ' must be a table')
    assert(not self.entries[name], 'akacross.config: ' .. name .. ' already registered')
    opts = opts or {}

    self.order[#self.order + 1] = name
    self.entries[name] = {
        table = tbl,
        clear = opts.clear,
        file = opts.file or (name .. '.json'),
        loaded = false,
        autosave = opts.autosave ~= false,
    }
    -- schema = false: deliberately unversioned (a legacy file read once to import it)
    if opts.schema ~= nil and opts.schema ~= false then
        local schema = opts.schema
        assert(type(schema) == 'table' and type(schema.version) == 'number'
            and schema.version >= 1 and schema.version == math.floor(schema.version),
            'akacross.config: ' .. name .. ' schema.version must be a whole number >= 1')
        local e = self.entries[name]
        e.schema = schema
        e.defaults, e.objects = config.snapshot(tbl)
    end
    return self
end

-- What a save would write now; nil if it cannot be encoded.
local function snapshot(e)
    if type(cjc.encode) ~= 'function' then return nil end
    local ok, body = pcall(cjc.encode, e.table)
    return ok and body or nil
end
--[[
    FINGERPRINT (0.5.0) - how poll() notices a change without encoding.

    ImGui widgets write straight into an entry's cdata, so nothing tells the
    set a value changed: it has to look. It used to look by ENCODING every
    entry twice a second and comparing the text - for autobind that was 1.7 ms
    and ~285 KB of garbage in one frame, every 500 ms, the worst spike in its
    main loop (/perf thread:autobind/config, 2026-10-09), and the same smaller
    spike in every mod that autosaves.

    Now each look walks the entry and compares every value with what the last
    look saw, updating that copy in place: numbers, strings and booleans by
    value, a sub-table by identity, a cdata array or struct (bool[1],
    float[2], char[N], ImVec4) byte by byte against a saved copy, a pointer by
    address. Nothing is allocated unless something changed. The encode only
    happens when a change has gone quiet and is about to be written - and if
    it matches what was last written (a value changed back), nothing is.
]]
local ffiOk, ffi = pcall(require, 'ffi')
if not ffiOk then ffi = nil end
local END = {}   -- the key of a sub-table's closing slot: where it stops

local function cdataKind(v)
    local name = tostring(ffi.typeof(v))
    if name:find('[%*&]>$') then return 'ptr' end
    if name:find('%[') or name:find('struct') or name:find('union') then return 'blob' end
    return 'num'
end

-- Compare one value with its slot and update the slot; true when it changed.
local function slotChanged(fp, i, key, v)
    local s = fp[i]
    if not s then s = {}; fp[i] = s end
    local tv = type(v)
    local changed = s.k ~= key or s.t ~= tv
    s.k, s.t = key, tv
    if tv == 'cdata' and ffi then
        if changed or not ffi.istype(s.ct, v) then
            changed = true
            s.ct, s.kind = ffi.typeof(v), cdataKind(v)
            if s.kind == 'blob' then
                s.size = ffi.sizeof(v)
                s.buf = s.size and s.size > 0 and ffi.new('uint8_t[?]', s.size) or nil
            end
        end
        if s.kind == 'blob' then
            if not s.buf then return changed end
            local n, p, b = s.size, ffi.cast('const uint8_t *', v), s.buf
            if not changed then
                for j = 0, n - 1 do
                    if p[j] ~= b[j] then changed = true; break end
                end
            end
            if changed then ffi.copy(b, p, n) end
        else
            local a = s.kind == 'ptr' and tonumber(ffi.cast('uintptr_t', v)) or tonumber(v)
            if a ~= s.v and not (a ~= a and s.v ~= s.v) then changed = true; s.v = a end
        end
        return changed
    end
    -- NaN never equals itself: one that stays NaN is not a change
    if s.v ~= v and not (v ~= v and s.v ~= s.v) then changed = true end
    s.v = v
    return changed
end

local function walk(fp, t, i, depth, changed)
    for k, v in pairs(t) do
        i = i + 1
        if slotChanged(fp, i, k, v) then changed = true end
        if type(v) == 'table' and depth < 32 then
            i, changed = walk(fp, v, i, depth + 1, changed)
            i = i + 1
            if slotChanged(fp, i, END, nil) then changed = true end
        end
    end
    return i, changed
end

--- True when anything in the entry differs from the last look (or the
--- baseline markClean set); the copy is brought up to date either way.
local function fingerprintChanged(e)
    local fp = e.fp
    if not fp then fp = {n = 0}; e.fp = fp end
    local n, changed = walk(fp, e.table, 0, 0, false)
    if n ~= fp.n then changed = true; fp.n = n end
    return changed
end

local function markClean(e)
    e.snapshot, e.pending, e.dirty = snapshot(e), nil, false
    fingerprintChanged(e)   -- the baseline: what was just loaded or written
end

--- True once `name` has loaded successfully at least once.
function Set:loaded(name)
    local e = self.entries[name]
    return e ~= nil and e.loaded
end

function Set:path(name)
    local e = self.entries[name]
    return e and (self.dir .. e.file) or nil
end

function Set:get(name)
    local e = self.entries[name]
    return e and e.table or nil
end

function Set:names()
    local out = {}
    for i, n in ipairs(self.order) do out[i] = n end
    return out
end

-- Iterate one entry or all of them, in registration order.
function Set:_each(name, fn)
    if name then
        local e = self.entries[name]
        if not e then
            self.log(('akacross.config: no config named %q in %s')
                :format(tostring(name), tostring(self.namespace)))
            return 0
        end
        fn(name, e)
        return 1
    end
    for _, n in ipairs(self.order) do fn(n, self.entries[n]) end
    return #self.order
end

--[[
    load(name?) -> count

    Runs each clear hook first, then cjc.load, which creates the file from the
    in-memory defaults when it does not exist yet. Each load is pcall'd: one
    corrupt config must not take the rest of the set - and the mod - down with
    it. A failed entry keeps its defaults and says so.

    THE CLEAR HOOK ONLY RUNS WHEN THE FILE EXISTS, and that guard is the whole
    point of it. Clearing exists to stop an on-disk list merging into a
    populated in-memory one. With no file there is nothing to merge, and cjc
    treats a missing file as "write what is in memory now" - so clearing first
    would persist the EMPTIED table as the initial config and destroy the
    defaults permanently.

    That is not hypothetical: it shipped. Both extracted mods wrote a
    keybinds.json with every `Keys` list empty on their first run, so no bind
    could ever fire. autobind's original guarded this with
    `if doesFileExist(Files.keybinds)`; the guard did not survive the move into
    this module, and now lives here where every caller gets it.
]]
function Set:load(name)
    return self:_each(name, function(n, e)
        local path = self.dir .. e.file
        local existed = e.schema and (fileExists(path) or fileExists(path .. '.bak'))
        local before = e.schema and existed and (readFile(path) or readFile(path .. '.bak'))
        -- A layout this version will not read is never handed to cjc: it is
        -- backed up and removed first, so the load writes the defaults.
        if existed and self:_preWipe(n, e, before) then existed = false end
        if e.clear and not e.wiped then
            -- The hook gets the file's raw text, not just the table. Clearing
            -- blind wipes entries the file does NOT contain, and the merge
            -- afterwards only restores what IS in the file - so every newly
            -- added default (a keybind added in a later version) came back
            -- EMPTY on any install with an older config. The hook uses the
            -- content to clear only what will be restored.
            local raw = readFile(path)
            if raw then
                local ok, err = pcall(e.clear, e.table, raw)
                if not ok then
                    self.log(('akacross.config: %s clear hook failed: %s'):format(n, tostring(err)))
                end
            end
        end
        local ok, err = pcall(cjc.load, self.dir .. e.file, e.table)
        if ok then
            e.loaded = true
            -- clean as loaded: whatever the schema pass changes is a pending
            -- edit, so autosave writes the repaired file
            markClean(e)
            if e.schema then self:_applySchema(n, e, existed, before) end
        else
            self.log(('akacross.config: failed to load %s: %s'):format(n, tostring(err)))
        end
    end)
end

--[[
    save(name?) -> count

    cjc attaches __call on load, so an unloaded table has no way to save
    itself. Calling save() before load() is a programming error rather than a
    runtime condition, so it is reported rather than silently skipped.
]]
-- Returns the number of entries visited and how many of them failed to save.
function Set:save(name)
    local failures = 0
    local count = self:_each(name, function(n, e)
        if not e.loaded then
            self.log(('akacross.config: %s not loaded, refusing to save'):format(n))
            failures = failures + 1
            return
        end
        local ok, err = pcall(e.table)
        if ok then
            markClean(e)
        else
            failures = failures + 1
            self.log(('akacross.config: failed to save %s: %s'):format(n, tostring(err)))
        end
    end)
    return count, failures
end

-- reset(name?) -> count. Back to the defaults captured at first load.
function Set:reset(name)
    return self:_each(name, function(n, e)
        if not e.loaded then
            self.log(('akacross.config: %s not loaded, refusing to reset'):format(n))
            return
        end
        local ok, err = pcall(e.table, "reset")
        if ok then
            markClean(e)
        else
            self.log(('akacross.config: failed to reset %s: %s'):format(n, tostring(err)))
        end
    end)
end

--[[
    autosave{quiet = 2000, every = 500}: `every` is how often poll() really
    looks (each look walks every entry - FINGERPRINT above - and encodes only
    one about to be written), so a mod may call poll() from every tick of its
    main loop.
]]
function Set:autosave(opts)
    self.quiet = (opts and opts.quiet) or 2000
    self.every = (opts and opts.every) or 500
    self.watching = true
    return self
end

-- Saves each changed entry once it has been quiet for `quiet` ms; `force` saves
-- every pending change now. A clock that went backwards counts as quiet. Returns
-- how many entries were written.
function Set:poll(now, force)
    if not self.watching then return 0 end
    if not force and self.lastPoll and now >= self.lastPoll and now - self.lastPoll < (self.every or 0) then
        return 0
    end
    self.lastPoll = now
    local written = 0
    for _, n in ipairs(self.order) do
        local e = self.entries[n]
        if e.loaded and e.autosave then
            -- a change restarts the quiet period; nothing is encoded to find it
            if fingerprintChanged(e) then e.dirty, e.changedAt = true, now end
            if e.dirty and (force or now < e.changedAt or now - e.changedAt >= self.quiet) then
                local body = snapshot(e)
                if body == nil or body == e.snapshot then
                    e.dirty = false   -- unencodable, or changed back to what is on disk
                else
                    local ok, err = pcall(e.table)
                    if ok then
                        e.snapshot, e.dirty, e.failed = body, false, nil
                        written = written + 1
                    else
                        -- Retry after another quiet period, and say so once.
                        e.changedAt = now
                        if not e.failed then
                            self.log(('akacross.config: autosave of %s failed: %s'):format(n, tostring(err)))
                        end
                        e.failed = true
                    end
                end
            end
        end
    end
    return written
end

function Set:flush() return self:poll(0, true) end

--- A change the mod knows about: the next poll() looks at once instead of
--- waiting out `every`.
function Set:touch() self.lastPoll = nil end

-- ===========================================================================
-- SCHEMA (0.4.0) - see the header
-- ===========================================================================

local function isCdata(v) return type(v) == 'cdata' end

-- A copy of `v` that shares nothing with it; cdata is cloned byte for byte.
local function clone(v, seen)
    if type(v) == 'table' then
        seen = seen or {}
        if seen[v] then return seen[v] end
        local out = {}
        seen[v] = out
        for k, x in pairs(v) do out[k] = clone(x, seen) end
        return out
    elseif isCdata(v) and ffi then
        local ok, copy = pcall(function()
            local c = ffi.new(ffi.typeof(v))
            ffi.copy(c, v, ffi.sizeof(v))
            return c
        end)
        if ok then return copy end
        return v
    end
    return v
end

local function sameCtype(a, b)
    if not ffi then return true end
    local ok, same = pcall(function() return ffi.typeof(a) == ffi.typeof(b) end)
    return ok and same
end

-- A record is a table with at least one string key; anything else (a list,
-- an empty table, a map the user fills) is data and only type-checked.
local function isRecord(t)
    for k in pairs(t) do if type(k) == 'string' then return true end end
    return false
end

local function joinPath(path, k) return path == '' and tostring(k) or (path .. '.' .. tostring(k)) end

--- snapshot(tbl) -> defaults, objects: a deep copy, and every table and cdata
--- object inside a record by path, so a repair can put the ORIGINAL back.
function config.snapshot(tbl)
    local objects = {}
    local function walk(t, path)
        for k, v in pairs(t) do
            if type(v) == 'table' or isCdata(v) then
                local p = joinPath(path, k)
                objects[p] = v
                if type(v) == 'table' and isRecord(v) then walk(v, p) end
            end
        end
    end
    walk(tbl, '')
    return clone(tbl), objects
end

-- Put `d` (a default) into `orig` (the object the mod holds) and return it.
local function restoreInto(orig, d, path, objects)
    if isCdata(orig) and isCdata(d) and ffi and sameCtype(orig, d) then
        pcall(ffi.copy, orig, d, ffi.sizeof(d))
        return orig
    elseif type(orig) == 'table' and type(d) == 'table' then
        for k in pairs(orig) do orig[k] = nil end
        for k, v in pairs(d) do
            local p = joinPath(path, k)
            local o = objects[p]
            if o ~= nil and (type(v) == 'table' or isCdata(v)) then
                orig[k] = restoreInto(o, v, p, objects)
            else
                orig[k] = clone(v)
            end
        end
        return orig
    end
    return clone(d)
end

local function isNaNCell(v)
    if not ffi then return false end
    local ok, nan = pcall(function()
        local x = v[0]
        return type(x) == 'number' and x ~= x
    end)
    return ok and nan
end

--- repair(t, defaults, objects[, path, seen]) -> count of values put back to
--- their default; `seen`, when given, collects their paths
function config.repair(t, d, objects, path, seen)
    path = path or ''
    local fixed = 0
    local function fix(p) fixed = fixed + 1; if seen then seen[#seen + 1] = p end end
    for k, dv in pairs(d) do
        local tv, p = t[k], joinPath(path, k)
        -- Absent is not wrong: cjc merges a file INTO the defaults, so a key is
        -- only missing after a load when a clear hook or a migration removed it
        -- on purpose (a default skin the player deleted from a list). Putting
        -- it back would undo the player's edit.
        if tv == nil then
            -- left alone
        elseif isCdata(dv) then
            if not (isCdata(tv) and sameCtype(tv, dv)) then
                t[k] = restoreInto(objects[p] or clone(dv), dv, p, objects); fix(p)
            elseif isNaNCell(tv) then
                restoreInto(tv, dv, p, objects); fix(p)
            end
        elseif type(dv) == 'table' then
            if type(tv) ~= 'table' then
                t[k] = restoreInto(objects[p] or {}, dv, p, objects); fix(p)
            elseif isRecord(dv) then
                fixed = fixed + config.repair(tv, dv, objects, p, seen)
            end
        elseif type(dv) == 'number' then
            if type(tv) ~= 'number' or tv ~= tv then t[k] = dv; fix(p) end
        elseif type(tv) ~= type(dv) then
            t[k] = dv; fix(p)
        end
    end
    return fixed
end

--- reset(t, defaults, objects): every default back, every other key gone,
--- the objects the mod holds kept.
function config.resetTo(t, d, objects)
    restoreInto(t, d, '', objects or {})
end

--- clampRanges(t, ranges) -> count clamped. `ranges` maps 'a.b' to {min, max}.
function config.clampRanges(t, ranges)
    local clamped = 0
    for path, r in pairs(ranges or {}) do
        local parent, key = t, nil
        for part in tostring(path):gmatch('[^%.]+') do
            if key ~= nil then parent = type(parent) == 'table' and parent[key] or nil end
            key = part
        end
        if type(parent) == 'table' and key ~= nil then
            local v = parent[key]
            local lo, hi = r[1], r[2]
            if type(v) == 'number' then
                local c = math.max(lo, math.min(hi, v))
                if c ~= v then parent[key] = c; clamped = clamped + 1 end
            elseif isCdata(v) then
                pcall(function()
                    local x = v[0]
                    if type(x) == 'number' then
                        local c = math.max(lo, math.min(hi, x))
                        if c ~= x then v[0] = c; clamped = clamped + 1 end
                    end
                end)
            end
        end
    end
    return clamped
end

-- ---------------------------------------------------------------------------
-- Declared field specs (keybinds' engine, 0.4.0)
-- ---------------------------------------------------------------------------
--[[
    conformFields(fields, raw, index) builds a FRESH record from specs: nothing
    in `raw` is kept by reference, unknown fields are dropped, and a value of
    the wrong type or out of range becomes the default (or is clamped).

    kinds
        boolean   {default}
        number    {default, min, max}           clamped; NaN -> default
        integer   {default, min, max}           floored and clamped
        text      {default, max}                control chars stripped, cut at max
        enum      {set, default | required}
        flags     {keys}                        {key = bool} over exactly `keys`
        table     {fields}                      a nested record
        list      {item, max}                   records; non-tables and items
                                                missing a required field dropped
        chord     {maxKeys, types}              writes `keys` and `types`; any bad
                                                key or type drops the chord whole
    options
        required  the record is dropped when this field is invalid
        onlyIf    function(record so far) -> false stores `empty` instead
        default   a value, or function(index) for list items
]]

--- Printable text only, at most `limit` bytes.
function config.cleanText(value, limit)
    if type(value) ~= 'string' then return '' end
    return (value:gsub('%c', '')):sub(1, limit)
end

function config.wholeNumber(value, lo, hi, default)
    if type(value) ~= 'number' or value ~= value then return default end
    return math.max(lo, math.min(hi, math.floor(value)))
end

function config.flags(order, from)
    local out = {}
    for _, key in ipairs(order) do out[key] = type(from) == 'table' and from[key] == true end
    return out
end

local CHORD_TYPES = {KeyDown = true, KeyPressed = true}

--- Two parallel lists that are only valid together. -> keys, types
function config.conformChord(keys, types, maxKeys, typeSet)
    typeSet = typeSet or CHORD_TYPES
    if type(keys) ~= 'table' or type(types) ~= 'table' or #keys > maxKeys then return {}, {} end
    for i = 1, #keys do
        local vk = keys[i]
        if type(vk) ~= 'number' or vk ~= math.floor(vk) or vk < 1 or vk > 254 or not typeSet[types[i]] then
            return {}, {}
        end
    end
    local outKeys, outTypes = {}, {}
    for i = 1, #keys do outKeys[i], outTypes[i] = keys[i], types[i] end
    return outKeys, outTypes
end

local function defaultOf(f, index)
    if type(f.default) == 'function' then return f.default(index) end
    return f.default
end

local KINDS
KINDS = {
    boolean = function(f, v, index)
        if type(v) == 'boolean' then return v end
        return defaultOf(f, index)
    end,
    number = function(f, v, index)
        if type(v) ~= 'number' or v ~= v then return defaultOf(f, index) end
        return math.max(f.min, math.min(f.max, v))
    end,
    integer = function(f, v, index) return config.wholeNumber(v, f.min, f.max, defaultOf(f, index)) end,
    text = function(f, v, index)
        local s = config.cleanText(v, f.max)
        if s == '' then return defaultOf(f, index) end
        return s
    end,
    enum = function(f, v, index)
        if f.set[v] then return v end
        return defaultOf(f, index)
    end,
    flags = function(f, v) return config.flags(f.keys, v) end,
    table = function(f, v) return config.conformFields(f.fields, v) end,
    list = function(f, v)
        local out = {}
        if type(v) ~= 'table' then return out end
        for i = 1, math.min(#v, f.max) do
            if type(v[i]) == 'table' then
                local item = config.conformFields(f.item, v[i], #out + 1)
                if item then out[#out + 1] = item end
            end
        end
        return out
    end,
}

--- conformFields(fields, raw, index) -> fresh record, or nil when a required
--- field is invalid. `index` is the record's position, for defaults that use it.
function config.conformFields(fields, raw, index)
    if type(raw) ~= 'table' then raw = {} end
    local out = {}
    for _, f in ipairs(fields) do
        if f.kind == 'chord' then
            out.keys, out.types = config.conformChord(raw.keys, raw.types, f.maxKeys, f.types)
        elseif f.onlyIf and not f.onlyIf(out) then
            out[f.key] = f.empty
        else
            local value = KINDS[f.kind](f, raw[f.key], index)
            if value == nil and f.required then return nil end
            out[f.key] = value
        end
    end
    return out
end

-- ---------------------------------------------------------------------------
-- Layout versions
-- ---------------------------------------------------------------------------
local LAYOUTS = 'layouts.txt'

function Set:_layouts()
    if not self.layouts then
        self.layouts = {}
        local text = readFile(self.dir .. LAYOUTS) or ''
        for name, v in text:gmatch('([%w_%.%-]+)%s*=%s*(%d+)') do self.layouts[name] = tonumber(v) end
    end
    return self.layouts
end

function Set:_writeLayouts()
    local names = {}
    for name in pairs(self.layouts) do names[#names + 1] = name end
    table.sort(names)
    local lines = {'# akacross.config: the layout each file here was written at'}
    for _, name in ipairs(names) do lines[#lines + 1] = ('%s = %d'):format(name, self.layouts[name]) end
    writeBinary(self.dir .. LAYOUTS, table.concat(lines, '\n') .. '\n')
end

-- The layout `raw` (the file before load) was written at; 0 when none says.
function Set:_layoutOf(n, e, raw)
    local key = e.schema.inFile
    if key then
        -- cjc writes a number as ["number", 1]; a bare 1 is understood too
        local v = raw and (raw:match('"' .. key .. '"%s*:%s*%[%s*"number"%s*,%s*(%-?%d+)')
                           or raw:match('"' .. key .. '"%s*:%s*(%-?%d+)'))
        return tonumber(v) or 0
    end
    return self:_layouts()[n] or 0
end

function Set:_recordLayout(n, e)
    local key = e.schema.inFile
    if key then
        e.table[key] = e.schema.version
        return
    end
    local layouts = self:_layouts()
    if layouts[n] ~= e.schema.version then
        layouts[n] = e.schema.version
        self:_writeLayouts()
    end
end

--- Copy the file as it was on disk to <name>.schema<N>.json -> path or nil.
function Set:_backup(e, raw, layout)
    if not raw or raw == '' then return nil end
    local base = (self.dir .. e.file):gsub('%.json$', '') .. ('.schema%d'):format(layout)
    local target = base .. '.json'
    if fileExists(target) then target = base .. os.date('.%Y%m%d-%H%M%S') .. '.json' end
    if not writeBinary(target, raw) then return nil end
    return target
end

function Set:_wipe(n, e, raw, layout, why)
    local backup = self:_backup(e, raw, layout)
    if e.schema.reset then
        local ok, err = pcall(e.schema.reset, e.table)
        if not ok then self.log(('akacross.config: %s reset failed: %s'):format(n, tostring(err))) end
    else
        config.resetTo(e.table, e.defaults, e.objects)
    end
    local note = ('%s %s; reset to defaults%s.'):format(e.file, why,
        backup and (' (old file kept as ' .. backup:match('[^\\/]+$') .. ')') or '')
    self.log('akacross.config: warning: ' .. note)
    self.notesList = self.notesList or {}
    self.notesList[#self.notesList + 1] = note
end

--- Before cjc reads it: wipe a file whose layout is newer than this version or
--- below wipeBelow. -> true when it was wiped (the file is gone, backed up).
function Set:_preWipe(n, e, raw)
    e.wiped = nil
    local schema = e.schema
    local layout = self:_layoutOf(n, e, raw)
    local why
    if layout > schema.version then
        why = ('was written by a newer release (layout %d, this is %d)'):format(layout, schema.version)
    elseif layout < (schema.wipeBelow or 0) then
        why = ('uses layout %d, which this version no longer reads'):format(layout)
    end
    if not why then return false end
    self:_wipe(n, e, raw, layout, why)
    local path = self.dir .. e.file
    os.remove(path); os.remove(path .. '.bak')
    os.remove((path:gsub('\\', '/'))); os.remove((path:gsub('\\', '/')) .. '.bak')
    e.wiped = true
    return true
end

--- -> 'fresh' | 'current' | 'migrated' | 'wiped'
function Set:_applySchema(n, e, existed, raw)
    local schema = e.schema
    local layout = existed and self:_layoutOf(n, e, raw) or schema.version
    local outcome = existed and 'current' or (e.wiped and 'wiped' or 'fresh')
    if not existed then
        -- nothing on disk (or wiped before the load): the table is the defaults
    elseif layout < schema.version then
        local migrations = schema.migrations or {}
        for v = layout, schema.version - 1 do
            local step = migrations[v]
            local ok, err = true, nil
            if step then
                ok, err = pcall(step, e.table, raw)
            elseif v ~= 0 then
                ok, err = false, 'no migration from layout ' .. v
            end
            if not ok then
                self:_wipe(n, e, raw, layout, ('could not be upgraded (%s)'):format(tostring(err)))
                outcome = 'wiped'
                break
            end
        end
        if outcome ~= 'wiped' then outcome = 'migrated' end
    end

    local fixed, seen = 0, {}
    if schema.fields then
        local fresh = config.conformFields(schema.fields, e.table) or {}
        for k in pairs(e.table) do e.table[k] = nil end
        for k, v in pairs(fresh) do e.table[k] = v end
    else
        fixed = config.repair(e.table, e.defaults, e.objects, '', seen)
    end
    fixed = fixed + config.clampRanges(e.table, schema.ranges)
    if schema.conform then
        local ok, err = pcall(schema.conform, e.table, outcome)
        if not ok then self.log(('akacross.config: %s conform failed: %s'):format(n, tostring(err))) end
    end
    self:_recordLayout(n, e)
    if outcome == 'migrated' and layout > 0 then
        self.log(('akacross.config: %s upgraded from layout %d to %d'):format(e.file, layout, schema.version))
    end
    if fixed > 0 then
        self.log(('akacross.config: %s: %d value(s) were out of range or the wrong type - put back to their defaults%s')
            :format(e.file, fixed, #seen > 0 and (' (' .. table.concat(seen, ', ', 1, math.min(#seen, 6))
                .. (#seen > 6 and ', ...' or '') .. ')') or ''))
    end
    e.outcome = outcome
    return outcome
end

--- The wipe notes since the last call, for the mod to show once (chat).
function Set:notes()
    local out = self.notesList or {}
    self.notesList = {}
    return out
end

--- What the last load did to `name`: 'fresh' | 'current' | 'migrated' | 'wiped' | nil.
function Set:outcome(name)
    local e = self.entries[name]
    return e and e.outcome or nil
end

return config
