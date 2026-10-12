--[[
    akacross.deps - one dependency loader for every akacross MoonLoader script.

    WHY THIS EXISTS
    ---------------
    Three copies of the same loader had grown up independently (autobind ~647
    lines, reports ~100, autofps ~35), all the same shape - a manifest table
    plus a pcall(require) loop - with progressively more feature sanded off.
    Every new mod split out of autobind would have made it four. See
    docs/SHARED_RUNTIME.md.

    Tier 0 resolves, reports, and fails readably. The later tiers in this same
    module download, self-heal, resolve release manifests, and expose prepare()
    so entry scripts share the sync-then-load startup policy as well.

    USAGE
    -----
        local deps = require('akacross.deps')

        local M, report = deps.load({
            {name = 'moonloader', var = 'moonloader'},
            {name = 'akacross.mimgui',     var = 'imgui'},
            {name = 'fAwesome5',  var = 'fa', required = false},
        }, {label = 'AFPS'})

        if not report.ok then return end   -- deps already explained why

        local imgui = M.imgui

    WHY THE CALLER RETURNS INSTEAD OF deps
    --------------------------------------
    A module cannot abort the chunk that required it. When a required module is
    missing, load() prints the reason and installs a main() that surfaces it in
    chat once SA-MP is up - but the caller still has to `return`, and it must,
    or it will keep going and register hooks from a half-initialised state.
]]

local deps = {}
deps._VERSION = '0.9.7'  -- 0.9.7: the loaded-modules line is a count at info, the list at debug; 0.9.6: the version-mismatch line logs at info; 0.9.5: the running version read from MoonLoader's userdata script; 0.9.4: syncAssets ignores a manifest for another version; 0.9.3: ensureAssets never answers synchronously; 0.9.2: syncAssets{mod} - a mod's ASSETS against its installed manifest; 0.9.0: plan() never manages another mod's own files and never downgrades a newer copy on _COMPAT alone; 0.8.1: planAssets persists the hashes it computed
-- The default for this library's `log` option: the script's logger
-- (akacross.log, level read from each line's words), or print without it.
local DEFAULT_LOG do
    local ok, logM = pcall(require, 'akacross.log')
    DEFAULT_LOG = (ok and type(logM) == 'table' and logM.scope) and logM.scope('deps').line or print
end
-- Lines go to the script's logger (akacross.log: moonloader.log for warnings
-- and errors, logs\akacross.log for info and above); plain print without it.
local L do
    local ok, logM = pcall(require, 'akacross.log')
    L = (ok and type(logM) == 'table' and logM.scope) and logM.scope('deps') or setmetatable({}, {
        __index = function() return function(fmt, ...)
            print('[deps] ' .. (select('#', ...) > 0 and tostring(fmt):format(...) or tostring(fmt)))
        end end})
end


-- Colour of the in-chat fatal notice. Matches what autofps used before this
-- module existed.
local FATAL_COLOR = 0xAA3333

-- require() returns `true` for a module that returns nothing, so a truthiness
-- check alone is not enough to know we can index the result. `extras` is the
-- only thing that indexes it, so that is where this is enforced.
local function indexable(v)
    return type(v) == 'table' or type(v) == 'userdata'
end

local function defaultLabel()
    local ok, s = pcall(thisScript)
    if ok and s and s.name then return tostring(s.name):upper() end
    return 'SCRIPT'
end

--[[
    load(manifest, opts) -> modules, report

    manifest entries:
        name      module path passed to require()
        var       key the result is stored under in the returned table
        required  default true; a missing one is fatal
        extras    {alias = 'field'} - pulls fields out of the loaded module and
                  publishes them alongside it, for modules that are really a
                  bag of constants (moonloader's download_status, font_flag).
                  Works with or without `var`: omit `var` to publish only the
                  fields and not the module itself.

    opts:
        label            prefix for messages; defaults to the script name
        globals          also assign every var (and extra) into _G, for scripts
                         whose bodies reference the modules as bare globals
        abortOnMissing   default true; install the fatal main() and set
                         report.ok = false. Set false to keep a script's
                         pre-existing carry-on-regardless behaviour.
        quiet            suppress the two status lines

    report:
        ok        false only when a required module is missing AND
                  abortOnMissing is on
        loaded    array of module names that resolved
        failed    array of "name (error)" strings
        missing   array of required module names that did not resolve
]]
function deps.load(manifest, opts)
    opts = opts or {}
    local label = opts.label or defaultLabel()
    local abortOnMissing = opts.abortOnMissing ~= false

    local modules = {}
    local report = {ok = true, loaded = {}, failed = {}, missing = {}}

    -- Kept separate from `modules` so an entry can declare `extras` without
    -- also declaring a `var`. Some modules are only ever wanted for a field or
    -- two (moonloader's font_flag) and publishing the whole bag alongside them
    -- would put a name in the caller's table that it never asked for.
    local resolved = {}

    for i, dep in ipairs(manifest) do
        local ok, result = pcall(require, dep.name)
        if ok and result then
            resolved[i] = result
            if dep.var then modules[dep.var] = result end
            report.loaded[#report.loaded + 1] = dep.name
        else
            report.failed[#report.failed + 1] =
                ("%s (%s)"):format(dep.name, tostring(result))
            -- required defaults to true: a dependency you did not think about
            -- is one you cannot run without.
            if dep.required ~= false then
                report.missing[#report.missing + 1] = dep.name
            end
        end
    end

    -- Second pass so extras cannot observe a half-filled table.
    for i, dep in ipairs(manifest) do
        local mod = resolved[i]
        if dep.extras and mod then
            if indexable(mod) then
                for alias, field in pairs(dep.extras) do
                    modules[alias] = mod[field]
                end
            else
                report.failed[#report.failed + 1] =
                    ("%s (returned %s, cannot read extras)")
                        :format(dep.name, type(mod))
            end
        end
    end

    if opts.globals then
        for var, mod in pairs(modules) do
            _G[var] = mod
        end
    end

    if not opts.quiet then
        -- a count at info, the 20-40 names at debug: the list made every
        -- script's start a wall of text in logs\akacross.log. smoke.sh looks
        -- for "deps: loaded modules" as proof a mod got past this stage.
        L.info("loaded modules: %d", #report.loaded)
        if #report.loaded > 0 then L.debug("modules: %s", table.concat(report.loaded, ", ")) end
        if #report.failed > 0 then
            L.error("failed to load modules: %s", table.concat(report.failed, ", "))
        end
    end

    if #report.missing > 0 and abortOnMissing then
        report.ok = false
        local fatal = ("[%s] cannot start - missing required module(s): %s")
            :format(label, table.concat(report.missing, ", "))
        print(fatal)
        -- The script body is about to return, so nothing else will define
        -- main(). This one exists purely to get the reason in front of the
        -- user rather than leaving them with a silently absent script.
        _G.main = function()
            if isSampLoaded() then
                while not isSampAvailable() do wait(100) end
                sampAddChatMessage(fatal, FATAL_COLOR)
            end
        end
    elseif #report.missing > 0 then
        -- abortOnMissing off: still say it plainly, the caller opted to carry on
        L.warn("missing module(s), continuing anyway: %s", table.concat(report.missing, ", "))
    end

    return modules, report
end

-- ===========================================================================
-- TIER 1 - fetch, validate, install, version-heal
-- ===========================================================================
-- Everything below is optional to use and injectable: it knows about no
-- particular mod, holds no module-level state, and reads no global other than
-- the MoonLoader natives it cannot avoid (downloadUrlToFile, doesFileExist,
-- createDirectory, lua_thread). Paths, URLs, logging, progress and the JSON
-- codec are all handed in by the caller.
--
-- The logic is autobind's, which earned it the hard way. The comments on
-- installFile and download record actual bugs; do not "simplify" them away.

-- Default comparator: numeric parts compared left to right, with a letter
-- suffix (1.2b, 1.2beta) weighted below the same number without one. Callers
-- with their own scheme pass cfg.compareVersions instead.
local LETTER_WEIGHT = {
    A = 1, B = 2, C = 3, D = 4, E = 5,
    a = 1, b = 2, c = 3, d = 4, e = 5,
    alpha = 1, beta = 2, rc = 3, p = 4, h = 5,
}

function deps.compareVersions(v1, v2)
    local function parse(v)
        local parts = {}
        for num, letter in tostring(v):gmatch("(%d+)(%a*)") do
            parts[#parts + 1] = {num = tonumber(num), letter = letter:lower()}
        end
        return parts
    end
    local a, b = parse(v1), parse(v2)
    for i = 1, math.max(#a, #b) do
        local pa = a[i] or {num = 0, letter = ""}
        local pb = b[i] or {num = 0, letter = ""}
        if pa.num ~= pb.num then return pa.num > pb.num and 1 or -1 end
        local wa = LETTER_WEIGHT[pa.letter] or 0
        local wb = LETTER_WEIGHT[pb.letter] or 0
        if wa ~= wb then return wa > wb and 1 or -1 end
    end
    return 0
end

--[[
    validate(path) -> ok, why

    A downloaded file is not trustworthy just because it arrived. Three ways it
    can be garbage: zero length, an HTML/404 error page the server returned with
    a 200, or a truncated Lua file that parses nowhere near where it broke.
]]
function deps.validate(path)
    local file = io.open(path, "rb")
    if not file then return false, "unreadable" end
    local head = file:read(256) or ""
    file:close()
    if #head == 0 then return false, "empty file" end
    if head:find("^%s*<") or head:find("^%s*404") then
        return false, "error page (404?)"
    end
    if path:lower():find("%.lua$") then
        local chunk, parseErr = loadfile(path)
        if not chunk then return false, "Lua parse: " .. tostring(parseErr) end
    end
    return true
end

--[[
    installFile(staging, target) -> ok, err

    os.rename fails under Wine/Windows while ANY handle is still attached to
    either file (seen 2026-07-16: the downloader's handle on a just-finished
    .new); fall back to a byte copy, which only needs write access to the
    target.
]]
function deps.installFile(staging, target)
    os.remove(target)
    if os.rename(staging, target) then return true end
    local src = io.open(staging, "rb")
    if not src then return false, "cannot read staged file" end
    local content = src:read("*a")
    src:close()
    local dst, openErr = io.open(target, "wb")
    if not dst then
        return false, "cannot write target: " .. tostring(openErr)
    end
    dst:write(content)
    dst:close()
    os.remove(staging)
    return true
end

--[[
    missingOrEmpty(path) -> bool

    A path existing is not enough: a zero-byte or unreadable file (crashed
    download, disk hiccup) must count as MISSING so it goes back through the
    validated download path instead of poisoning a require() later.
]]
function deps.missingOrEmpty(path)
    if not doesFileExist(path) then return true end
    local file = io.open(path, "rb")
    if not file then return true end
    local size = file:seek("end")
    file:close()
    return not size or size == 0
end

local Installer = {}
Installer.__index = Installer

--[[
    newInstaller(cfg) -> installer

    cfg:
        libDir, libUrl            where localFile / localFiles resolve, both ends
        resourceDir, resourceUrl  same for resourceFile; optional
        stateFile                 path for the sync record; optional, and
                                  without it versionsToFetch does no loop
                                  suppression
        encodeJson, decodeJson    required only when stateFile is set
        compareVersions           defaults to deps.compareVersions
        log                       defaults to print
        onProgress                called with {status, current, done, total}

    Nothing here touches a global config table, so two mods can each hold their
    own installer over their own lib dir without interfering.
]]
function deps.newInstaller(cfg)
    cfg = cfg or {}
    return setmetatable({
        libDir = cfg.libDir,
        libUrl = cfg.libUrl,
        resourceDir = cfg.resourceDir,
        resourceUrl = cfg.resourceUrl,
        stateFile = cfg.stateFile,
        encodeJson = cfg.encodeJson,
        decodeJson = cfg.decodeJson,
        cmp = cfg.compareVersions or deps.compareVersions,
        log = cfg.log or DEFAULT_LOG,
        onProgress = cfg.onProgress or function() end,
    }, Installer)
end

local function joinPath(dir, file)
    return dir .. file:gsub("/", "\\")
end

--[[
    scan(manifest) -> missing

    Walks the same manifest tier 0 takes, reading `localFile` / `localFiles` /
    `resourceFile`, and returns {url =, path =} for every one that is absent or
    empty. Pure: no downloads, no side effects.
]]
function Installer:scan(manifest)
    local missing = {}
    for _, dep in ipairs(manifest) do
        local files = dep.localFiles or (dep.localFile and {dep.localFile})
        if files and self.libDir and self.libUrl then
            for _, file in ipairs(files) do
                local full = joinPath(self.libDir, file)
                if deps.missingOrEmpty(full) then
                    missing[#missing + 1] = {url = self.libUrl .. file, path = full}
                end
            end
        end
        if dep.resourceFile and self.resourceDir and self.resourceUrl then
            local full = joinPath(self.resourceDir, dep.resourceFile)
            if deps.missingOrEmpty(full) then
                missing[#missing + 1] =
                    {url = self.resourceUrl .. dep.resourceFile, path = full}
            end
        end
    end
    return missing
end

--[[
    download(files, onComplete)

    onComplete(ok, invalidFiles) once every file has arrived AND validated.

    Two ordering hazards are handled here and both were real bugs:

    1. The batch is counted BEFORE any download starts. A callback that fires
       synchronously (tiny or cached file) must not zero the counter while later
       files are still unqueued.

    2. Validation runs OUTSIDE the download callbacks. MoonLoader fires status 6
       before the downloader flushes and closes the file, so reading it
       in-callback can see 0 bytes - and the os.remove on that still-open handle
       fails silently, which is why a manual reload used to appear to "fix" it:
       the bytes had flushed by then. Hence the settle wait and the retry loop
       that only retries the two transient reasons.
]]
function Installer:download(files, onComplete)
    local total = #files
    local completed, finished = 0, false

    self.onProgress({status = "downloading", current = "", done = 0, total = total})

    if total == 0 then
        onComplete(false, {})
        return
    end

    local function onAllDone()
        -- raw lua_thread.create: this runs on the pre-module path, so no
        -- error-reporting wrapper from the calling mod is available yet
        lua_thread.create(function()
            wait(250) -- settle: let the downloader flush and close handles
            local invalid = {}
            for _, file in ipairs(files) do
                local okFile, why
                for attempt = 1, 8 do
                    okFile, why = deps.validate(file.path)
                    if okFile or (why ~= "empty file" and why ~= "unreadable") then
                        break -- valid, or definitively bad (error page / parse failure)
                    end
                    self.log(("still waiting on %s (attempt %d: %s)")
                        :format(file.path, attempt, why))
                    wait(250)
                end
                if okFile then
                    self.log("validated " .. file.path)
                else
                    if os.remove(file.path) then
                        self.log(("discarded invalid download %s (%s)")
                            :format(file.path, tostring(why)))
                    else
                        self.log(("invalid download %s (%s) could not be deleted - possibly still mid-write; it will be re-checked next launch")
                            :format(file.path, tostring(why)))
                    end
                    invalid[#invalid + 1] = {url = file.url, path = file.path, reason = why}
                end
            end
            onComplete(#invalid == 0, invalid)
        end)
    end

    for _, file in ipairs(files) do
        local folder = file.path:match("^(.*)[\\/].+$")
        if folder and #folder > 0 then createDirectory(folder) end

        local shortName = file.url:match("([^/]+)$") or file.url
        self.onProgress({status = "downloading", current = shortName,
                         done = completed, total = total})
        self.log("downloading " .. file.url)
        downloadUrlToFile(file.url, file.path, function(id, status)
            if status == 6 and not finished then
                completed = completed + 1
                self.onProgress({status = "downloading", current = shortName,
                                 done = completed, total = total})
                if completed >= total then
                    finished = true
                    self.onProgress({status = "validating", current = "",
                                     done = completed, total = total})
                    onAllDone()
                end
            end
        end)
    end
end

--[[
    versionCheck(pins) -> stale, satisfied

    pins: {name =, file =, installed = <string> or mod = <module>, required =}

    `installed` wins if given; otherwise the module's _VERSION is read, missing
    meaning "0.0.0" so an absent module always reads as stale.
]]
function Installer:versionCheck(pins)
    local stale, satisfied = {}, {}
    for _, pin in ipairs(pins) do
        local installed = pin.installed
            or (pin.mod and pin.mod._VERSION)
            or "0.0.0"
        if self.cmp(installed, pin.required) == -1 then
            stale[#stale + 1] = {
                name = pin.name, file = pin.file,
                installed = installed, required = pin.required,
            }
        else
            satisfied[#satisfied + 1] = pin.file
        end
    end
    return stale, satisfied
end

function Installer:readState()
    if not self.stateFile or not self.decodeJson then return {} end
    local file = io.open(self.stateFile, "r")
    if not file then return {} end
    local content = file:read("*a")
    file:close()
    if not content or content:find("^%s*$") then return {} end
    local ok, data = pcall(self.decodeJson, content)
    return (ok and type(data) == "table") and data or {}
end

function Installer:writeState(data)
    if not self.stateFile or not self.encodeJson then return end
    local file = io.open(self.stateFile, "w")
    if not file then return end
    file:write(self.encodeJson(data))
    file:close()
end

--[[
    versionsToFetch(stale, satisfied) -> fetch, stateChanged

    The loop guard. The state record remembers the required version last
    ATTEMPTED per file, so a repo that still serves the old lib cannot cause a
    download/reload loop forever: the second time we would ask for the same
    version of the same file, we skip it and say so. A file that reaches its pin
    clears its own record, so a later pin bump retries cleanly.

    Returns the subset worth downloading, and whether the record needs writing.
    The caller does the writing, because it must happen once, after it has
    decided to act.
]]
function Installer:versionsToFetch(stale, satisfied)
    local state = self:readState()
    local changed = false

    for _, file in ipairs(satisfied or {}) do
        if state[file] ~= nil then
            state[file] = nil
            changed = true
        end
    end

    local fetch = {}
    for _, lib in ipairs(stale or {}) do
        if state[lib.file] == lib.required then
            self.log(("Lib %s is still %s (need %s) after a previous redownload - the repo may not carry it yet, skipping.")
                :format(lib.name, lib.installed, lib.required))
        else
            fetch[#fetch + 1] = lib
        end
    end

    return fetch, changed, state
end

-- ---------------------------------------------------------------------------
-- Self-heal
-- ---------------------------------------------------------------------------
--[[
    selfHeal(cfg) -> true if a repair was started

    ONE IMPLEMENTATION. This was five near-identical copies - hud, driving,
    wanted, vstorage and fastmap each carried 78 to 96 lines of it - and they
    had already begun to drift: the marker path, the reinstall URL and the
    wording of every message were per-mod, but so were the details that
    matter (one checked `#head == 0`, another did not; the loop guard was
    spelled two different ways).

    WHAT IT IS FOR

    An install missing part of lib/ is otherwise terminal: deps.load() names
    the modules it cannot find and the mod refuses to start, with no way back
    except reinstalling. That is exactly what a partial extraction produces -
    drop in the entry, miss lib/akacross, and every shared module is gone. It
    is also what a single-file updater produces the first time a mod stops
    being a single file, which is how hud met it.

    WHY IT CANNOT USE THE REST OF THIS FILE

    It runs BEFORE the caller's first require(), because the point is to repair
    the very files require() is about to look for - so it uses nothing but
    MoonLoader natives. It cannot go through Installer:download either: that
    validates with deps.validate, and deps.lua is itself one of the files a
    broken install may be missing. The caller reaches this function through a
    pcall'd require and skips healing entirely when that fails, which is the
    honest answer - a healer that is itself absent cannot restore itself.

    RELOAD RATHER THAN CONTINUE. An entry builds its config tables, its window
    registry and its keybinds at load time, so there is no seam to resume from
    once the files arrive.

    LOOP GUARD. A reload after a download that fixed nothing would cycle
    forever. The marker records what was attempted; if the same files are still
    missing on the next pass, the mod reports and stays down.

    cfg:
        label         REQUIRED  short tag for the log lines, e.g. 'HUD'
        files         REQUIRED  relative paths under libDir, forward slashes
        baseUrl       REQUIRED  where a relative path is fetched from
        libDir        defaults to <working dir>\lib\
        markerDir     REQUIRED  a directory this mod owns, for the loop guard
        reinstallUrl  printed when the guard trips
        reload        REQUIRED  function that reloads the calling script
        log           defaults to print
]]
function deps.selfHeal(cfg)
    assert(cfg and cfg.label and cfg.files and cfg.baseUrl and cfg.markerDir and cfg.reload,
           'akacross.deps.selfHeal: label, files, baseUrl, markerDir and reload are required')

    local log = cfg.log or DEFAULT_LOG
    local function say(fmt, ...)
        log(('[%s] ' .. fmt):format(cfg.label, ...))
    end

    --[[
        Nothing to repair WITH means nothing to repair.

        The healer needs createDirectory, downloadUrlToFile and
        lua_thread.create, and the last is the cheapest to test for because it
        is the only one that has to be a TABLE. Outside the game - the host
        test suites load whole entry chunks under stubbed natives on Linux -
        the backslash paths below would report every file missing and the
        download would have nowhere to go.
    ]]
    if type(lua_thread) ~= 'table' or type(downloadUrlToFile) ~= 'function' then
        return false
    end

    local libDir = cfg.libDir or (getWorkingDirectory() .. '\\lib\\')
    local marker = cfg.markerDir .. '\\.selfheal'

    local function pathFor(rel) return libDir .. rel:gsub('/', '\\') end

    local missing = {}
    for _, rel in ipairs(cfg.files) do
        local f = io.open(pathFor(rel), 'rb')
        if f then
            local head = f:read(16)
            f:close()
            if not head or #head == 0 then missing[#missing + 1] = rel end
        else
            missing[#missing + 1] = rel
        end
    end
    if #missing == 0 then return false end

    local want = table.concat(missing, ',')
    local mf = io.open(marker, 'rb')
    local prev = mf and mf:read('*a') or nil
    if mf then mf:close() end
    if prev == want then
        say('%d file(s) still missing after a repair attempt - not retrying:', #missing)
        for _, rel in ipairs(missing) do log('       lib/' .. rel) end
        if cfg.reinstallUrl then say('reinstall from %s', cfg.reinstallUrl) end
        os.remove(marker)
        return false
    end

    createDirectory(cfg.markerDir)
    mf = io.open(marker, 'wb')
    if mf then mf:write(want); mf:close() end

    say('%d file(s) missing from lib/ - repairing from the release repo', #missing)

    local done, total = 0, #missing
    for _, rel in ipairs(missing) do
        local path = pathFor(rel)
        local dir = path:match('^(.*)\\[^\\]+$')
        if dir then createDirectory(dir) end
        downloadUrlToFile(cfg.baseUrl .. rel, path, function(_, status)
            if status == 6 then done = done + 1 end
        end)
    end

    lua_thread.create(function()
        local waited = 0
        while done < total and waited < 60000 do wait(250); waited = waited + 250 end
        wait(500)  -- settle: status 6 fires before the handle closes

        local bad = {}
        for _, rel in ipairs(missing) do
            local path = pathFor(rel)
            local ok = false
            local f = io.open(path, 'rb')
            if f then
                local head = f:read(256) or ''
                f:close()
                -- a 404 page is valid text and would otherwise install happily
                ok = #head > 0 and not head:find('^%s*<') and loadfile(path) ~= nil
            end
            if not ok then os.remove(path); bad[#bad + 1] = rel end
        end

        if #bad > 0 then
            say('repair failed for %d file(s); check your connection', #bad)
            for _, rel in ipairs(bad) do log('       lib/' .. rel) end
            return
        end
        os.remove(marker)
        say('repaired - reloading')
        cfg.reload()
    end)
    return true
end

-- ===========================================================================
-- TIER 2 - release manifests and the shared-library resolver (0.5.0)
-- ===========================================================================
--[[
    WHY THIS EXISTS

    lib/akacross is ONE folder shared by every mod, and a mod's files depend on
    each other, not just on the entry. Pinning from the entry alone (autobind's
    old `version =` pins) only ever covered the first level: when a shared
    library started calling a function new in ANOTHER library, nothing asked
    for the newer copy, and the satellite updaters replaced only their entry
    script. Updating one mod could equally hand an OLDER mod a library newer
    than it can use.

    THE MANIFEST

    Every release carries a generated manifest (lib/akacross/test/manifest.lua
    writes it): the files that release needs, each with the version it was
    built against, a URL pinned to that release's tag, and a requirement range.

        {
          schema = 1, mod = 'hud', version = '1.4.45', revision = 1,
          entry = 'hud.lua',
          entryUrl = 'https://gitlab.com/akacross/hud/-/raw/v1.4.45/hud.lua',
          files = {
            ['akacross/style.lua'] = {version = '0.8.0', compat = '0.0.0',
                                       url = '.../-/raw/v1.4.45/lib/akacross/style.lua'},
          },
          requires = {['akacross/style.lua'] = '>=0.8.0'},
        }

    The installed copy is lib/<mod>/manifest.lua (a Lua table, loaded in an
    empty environment - no JSON codec needed, which MoonLoader lacks outside
    the game). The release branch carries the same table as update.json
    `modules`, which a maintainer may EDIT after release: cap a range
    (`>=0.8.0 <0.9.0`), or point a file at an older tag's URL, so an old copy
    of a mod is never handed a library it cannot use.

    COMPATIBILITY

    A library's `_VERSION` says what it is; its optional `_COMPAT` says the
    OLDEST version it is still a drop-in for. It defaults to 0.0.0 (nothing
    ever broke) and is raised only by a breaking change - removing or changing
    an export. A requirement `>=R` accepts version V when V >= R, V is below any
    cap, and _COMPAT <= R.

    THE RESOLVER

    plan() takes every INSTALLED mod's manifest (an entry script whose file is
    gone no longer counts) and, per file, keeps the installed copy when it
    satisfies every mod; otherwise it picks the highest offered copy that does.
    When none does, it reports the conflict with the mods involved and changes
    nothing - an update that would break another mod is refused rather than
    installed. Versions are read from the file TEXT, never by require(), so a
    stale module that would crash on load can still be inspected.
]]

deps.MANIFEST_SCHEMA = 1

-- Forward declarations: the hash cache below reads and writes the same state
-- files the sync helpers do, and those are defined further down. A plain call
-- would resolve to a nil GLOBAL at runtime (caught the first time the cache
-- was exercised in the harness, not by any load-time check).
local readState, writeState

local function readAll(path)
    local f = io.open(path, 'rb')
    if not f then f = io.open((path:gsub('\\', '/')), 'rb') end
    if not f then return nil end
    local s = f:read('*a')
    f:close()
    return s
end

local function writeAll(path, text)
    local f = io.open(path, 'wb')
    if not f then return false end
    f:write(text)
    f:close()
    return true
end

--[[
    FILE HASHES (0.6.0)

    A version is a claim; a hash is the bytes. The manifest carries a sha256
    per file, and it buys three things:

      * a download is verified against the manifest before it is installed -
        stronger than "it parses", and the only check that catches a stale CDN
        copy or a truncated transfer that happens to be valid Lua;
      * a file whose version matches but whose bytes do not is LOCALLY
        MODIFIED. That is a developer editing a library in place, and an update
        must leave it alone rather than quietly reverting the work. It is
        reported, and only a reinstall replaces it;
      * the release check can tell "changed" from "changed and re-versioned"
        exactly.

    Hashing every file on every plan would be wasteful, so hashes are cached in
    config/akacross/hashes.lua against the file's size and modification time
    (lfs when the install has it, size alone when it does not) and recomputed
    only when one of those moves.
]]
local hashModule
local function hasher()
    if hashModule == nil then
        local ok, mod = pcall(require, 'akacross.hash')
        hashModule = (ok and type(mod) == 'table' and mod.file) and mod or false
    end
    return hashModule or nil
end

local function hashStagedFiles(paths)
    if #paths == 0 then return {} end

    local results
    local ok, lanes = pcall(require, 'lanes')
    if ok then
        local started, lane = pcall(function()
            local generate = lanes.gen('*', {
                package = {path = package.path, cpath = package.cpath},
            }, function(stagedPaths)
                local h = require('akacross.hash')
                local hashes = {}
                for i, path in ipairs(stagedPaths) do
                    hashes[i] = h.file(path) or false
                end
                return hashes
            end)
            return generate(paths)
        end)
        if started and lane then
            local status = lane.status
            while status == 'pending' or status == 'running' or status == 'waiting' do
                wait(0)
                status = lane.status
            end
            if status == 'done' then
                local received, value = pcall(function() return lane[1] end)
                if received and type(value) == 'table' and #value == #paths then
                    results = value
                end
            end
        end
    end

    if results then return results end
    local h = hasher()
    results = {}
    for i, path in ipairs(paths) do
        results[i] = (h and h.file(path)) or false
    end
    return results
end

local lfsModule
local function fileStamp(path)
    if lfsModule == nil then
        local ok, mod = pcall(require, 'lfs')
        lfsModule = (ok and type(mod) == 'table' and mod.attributes) and mod or false
    end
    local size, mtime
    if lfsModule then
        local ok, attr = pcall(lfsModule.attributes, path)
        if ok and type(attr) == 'table' then size, mtime = attr.size, attr.modification end
    end
    if not size then
        local f = io.open(path, 'rb') or io.open((path:gsub('\\', '/')), 'rb')
        if f then size = f:seek('end'); f:close() end
    end
    return size, mtime
end

local hashCache          -- path -> {size, mtime, sha}
local hashCacheDirty = false
local hashCachePath

--- sha256 of a file, cached against its size and mtime. nil when the file is
--- unreadable or akacross.hash is missing.
function deps.fileHash(path, workDir)
    local h = hasher()
    if not h then return nil end
    if not hashCache then
        hashCachePath = (workDir or getWorkingDirectory()) .. '\\config\\akacross\\hashes.lua'
        hashCache = readState(hashCachePath)
    end
    local size, mtime = fileStamp(path)
    if not size then return nil end
    local key = tostring(path):gsub('\\', '/')
    local entry = hashCache[key]
    if entry and entry.size == size and entry.mtime == mtime and entry.sha then
        return entry.sha, size
    end
    local sha = h.file(path)
    if not sha then return nil end
    hashCache[key] = {size = size, mtime = mtime, sha = sha}
    hashCacheDirty = true
    return sha, size
end

--- Write the hash cache back, once, after a pass that may have filled it.
function deps.flushHashCache()
    if hashCacheDirty and hashCachePath then
        createDirectory(hashCachePath:match('^(.*)[\\/][^\\/]+$'))
        writeState(hashCachePath, hashCache)
        hashCacheDirty = false
    end
end

--- The version metadata in a file's text: {version =, compat =}, or nil when
--- the file is missing or empty. A file without `_VERSION` (third-party code
--- shipped as-is) reports version nil and can only be required to be present.
function deps.fileMeta(path)
    local text = readAll(path)
    if not text or #text == 0 then return nil end
    return {
        version = text:match("_VERSION%s*=%s*['\"]([^'\"]+)['\"]"),
        compat = text:match("_COMPAT%s*=%s*['\"]([^'\"]+)['\"]"),
    }
end

--- '>=0.2.2', '0.2.2' (same), '>=0.2.2 <0.3.0', '<0.3.0', '' or '*' (present),
--- and '=0.2.2' - EXACTLY that version, which is what a deliberate downgrade
--- asks for: a mod's own files have no compatibility contract with each other,
--- so going back to an older release means going back to its copies, not to
--- "at least" them.
function deps.parseRange(s)
    local range = {}
    s = tostring(s or '')
    for op, v in s:gmatch('([<>=]*)%s*([%w%.]+)') do
        if op == '<' then range.max = v
        elseif op == '=' or op == '==' then range.exact = v
        else range.min = v
        end
    end
    return range
end

--- Does an installed or offered copy satisfy one requirement? -> ok, why
function deps.satisfies(meta, rangeStr, cmp)
    cmp = cmp or deps.compareVersions
    if not meta then return false, 'missing' end
    local range = deps.parseRange(rangeStr)
    if range.exact then
        if not meta.version then return false, 'has no version' end
        if cmp(meta.version, range.exact) ~= 0 then
            return false, ('%s is not %s'):format(meta.version, range.exact)
        end
        return true
    end
    if range.min then
        if not meta.version then return false, 'has no version' end
        if cmp(meta.version, range.min) < 0 then
            return false, ('%s is older than %s'):format(meta.version, range.min)
        end
        if meta.compat and cmp(meta.compat, range.min) > 0 then
            return false, ('%s dropped compatibility below %s'):format(meta.version, meta.compat)
        end
    end
    if range.max and meta.version and cmp(meta.version, range.max) >= 0 then
        return false, ('%s is not below %s'):format(meta.version, range.max)
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Manifest files
-- ---------------------------------------------------------------------------
local function isRelPath(p)
    return type(p) == 'string' and p ~= '' and not p:find('%.%.')
        and not p:find('^[\\/]') and not p:find(':')
end

--- Shape-check a manifest from ANY source (a local file or remote JSON). Paths
--- must be plain lib-relative ones and URLs http(s): a manifest is data a
--- maintainer can edit after release, and a bad one must never write outside
--- lib/. Returns the manifest, or nil and why.
function deps.checkManifest(m)
    if type(m) ~= 'table' then return nil, 'not a table' end
    if type(m.mod) ~= 'string' or not m.mod:find('^[%w_]+$') then return nil, 'bad mod name' end
    if type(m.version) ~= 'string' then return nil, 'no version' end
    if type(m.files) ~= 'table' or type(m.requires) ~= 'table' then return nil, 'no files/requires' end
    if m.entry ~= nil and not isRelPath(m.entry) then return nil, 'bad entry path' end
    for path, f in pairs(m.files) do
        if not isRelPath(path) or type(f) ~= 'table' then return nil, 'bad file ' .. tostring(path) end
        if f.url ~= nil and (type(f.url) ~= 'string' or not f.url:find('^https?://')) then
            return nil, 'bad url for ' .. path
        end
        if f.sha256 ~= nil and (type(f.sha256) ~= 'string' or not f.sha256:find('^%x%x%x%x+$')) then
            return nil, 'bad sha256 for ' .. path
        end
    end
    for path, r in pairs(m.requires) do
        if not isRelPath(path) or type(r) ~= 'string' then return nil, 'bad requirement ' .. tostring(path) end
    end
    if m.assets ~= nil then
        if type(m.assets) ~= 'table' then return nil, 'bad assets' end
        for path, a in pairs(m.assets) do
            if not isRelPath(path) or type(a) ~= 'table' then return nil, 'bad asset ' .. tostring(path) end
            if type(a.url) ~= 'string' or not a.url:find('^https?://') then return nil, 'bad asset url for ' .. path end
            if a.sha256 ~= nil and (type(a.sha256) ~= 'string' or not a.sha256:find('^%x%x%x%x+$')) then
                return nil, 'bad asset sha256 for ' .. path
            end
            if a.fallback ~= nil then
                if type(a.fallback) ~= 'table' or not isRelPath(a.fallback.path or '')
                    or type(a.fallback.url) ~= 'string' or not a.fallback.url:find('^https?://') then
                    return nil, 'bad asset fallback for ' .. path
                end
            end
        end
    end
    return m
end

--- Load an installed manifest.lua in an empty environment.
function deps.loadManifest(path)
    local text = readAll(path)
    if not text then return nil, 'missing' end
    local chunk, err = loadstring(text, '=manifest')
    if not chunk then return nil, err end
    setfenv(chunk, {})
    local ok, m = pcall(chunk)
    if not ok then return nil, m end
    return deps.checkManifest(m)
end

-- Deterministic Lua source for a manifest: sorted keys, strings escaped with
-- %q, so a regenerated manifest diffs cleanly.
local function serialize(v, indent)
    indent = indent or ''
    local t = type(v)
    if t == 'string' then return ('%q'):format(v) end
    if t == 'number' or t == 'boolean' then return tostring(v) end
    if t ~= 'table' then return 'nil' end
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local inner = indent .. '    '
    local out = {'{'}
    for _, k in ipairs(keys) do
        local key = (type(k) == 'string' and k:find('^[%a_][%w_]*$')) and k
            or ('[' .. serialize(k) .. ']')
        out[#out + 1] = ('\n%s%s = %s,'):format(inner, key, serialize(v[k], inner))
    end
    out[#out + 1] = '\n' .. indent .. '}'
    return table.concat(out)
end
deps.serialize = serialize

function deps.writeManifest(path, m)
    return writeAll(path, '-- Generated release manifest. See lib/akacross/deps.lua (TIER 2).\nreturn ' .. serialize(m) .. '\n')
end

--- Every installed mod's manifest: lib/<mod>/manifest.lua whose entry script
--- still exists. `except` skips one mod (the one an update is replacing).
function deps.installedManifests(workDir, except)
    local list = {}
    if type(findFirstFile) ~= 'function' then return list end
    local libDir = workDir .. '\\lib\\'
    local handle, name = findFirstFile(libDir .. '*')
    while handle and name do
        if name ~= '.' and name ~= '..' and name ~= except then
            local m = deps.loadManifest(libDir .. name .. '\\manifest.lua')
            if m and m.mod == name then
                local entry = m.entry and (workDir .. '\\' .. m.entry:gsub('/', '\\'))
                if not entry or not deps.missingOrEmpty(entry) then
                    list[#list + 1] = m
                end
            end
        end
        name = findNextFile(handle)
    end
    if handle then findClose(handle) end
    return list
end

-- ---------------------------------------------------------------------------
-- The planner (pure)
-- ---------------------------------------------------------------------------
--[[
    plan(manifests, opts) -> {fetch = {...}, conflicts = {...}, ok = bool}

    opts.readMeta(path)  meta for a lib-relative path (default: fileMeta under
                         opts.libDir)
    opts.cmp             version comparator
    opts.owner           the mod doing the planning (sync's and planRelease's
                         cfg.mod); see OTHER MODS' OWN FILES below

    fetch[i]     = {path, url, version, from, installed}
    conflicts[i] = {path, installed, constraints = {{mod, range, why}}}
    newer[i]     = {path, installed, constraints} - kept, see NEVER BACKWARDS
    foreign[i]   = path - another mod's own file, not planned at all

    OTHER MODS' OWN FILES (0.9.0). lib/<mod>/ belongs to <mod>: its entry and
    its modules are one set versioned by that mod's release, and only that
    mod knows which release is actually running. Another mod reading its
    installed manifest does not - the manifest can be older than the entry (a
    dev build, or an entry updated by a path that did not rewrite it). That is
    how fastmap "repaired" autobind/utils.lua 0.2.3 back to 0.2.2 from
    autobind's b62 manifest while autobind b64 was running. So with an owner
    set, a path under another installed mod's folder is skipped entirely -
    no row, no fetch, no conflict - unless the owner itself requires it,
    which is deliberate (and still subject to NEVER BACKWARDS).

    NEVER BACKWARDS (0.9.0). An installed copy NEWER than every minimum it is
    asked for is never swapped for an older one just because its own _COMPAT
    says it dropped something. That is the file describing itself, not anybody
    asking for an older copy, and the newer file is far more often work in
    progress than a leftover. The row is 'newer' (kept, reported). A downgrade
    still happens when a requirement deliberately excludes the installed
    version - an exact pin (going back to an older release, pinOwnFiles) or a
    maintainer's cap (`<0.9.0`) - or under a reinstall (opts.force) of a mod
    that requires the file, the explicit "give me the published copy" button.
]]
function deps.plan(manifests, opts)
    opts = opts or {}
    local cmp = opts.cmp or deps.compareVersions
    local readMeta = opts.readMeta or function(path)
        return deps.fileMeta(opts.libDir .. path:gsub('/', '\\'))
    end

    local modNames = {}
    for _, m in ipairs(manifests) do modNames[m.mod] = true end
    local function foreign(path, list)
        if not opts.owner then return false end
        local top = path:match('^([^/]+)/')
        if not top or top == opts.owner or not modNames[top] then return false end
        for _, c in ipairs(list) do
            if c.mod == opts.owner then return false end
        end
        return true
    end

    local constraints, offers, paths = {}, {}, {}
    for _, m in ipairs(manifests) do
        for path, range in pairs(m.requires) do
            if not constraints[path] then
                constraints[path] = {}
                paths[#paths + 1] = path
            end
            table.insert(constraints[path], {mod = m.mod, range = range})
        end
        for path, f in pairs(m.files) do
            if f.url then
                offers[path] = offers[path] or {}
                table.insert(offers[path], {version = f.version, compat = f.compat, url = f.url,
                                            sha256 = f.sha256, size = f.size, from = m.mod})
            end
        end
    end
    table.sort(paths)

    local result = {fetch = {}, conflicts = {}, rows = {}, newer = {}, foreign = {}, ok = true}
    for _, path in ipairs(paths) do
        local list = constraints[path]
        local function fits(meta)
            for _, c in ipairs(list) do
                if not deps.satisfies(meta, c.range, cmp) then return false end
            end
            return true
        end

        if foreign(path, list) then
            result.foreign[#result.foreign + 1] = path
            goto continue
        end

        local installed = readMeta(path)
        local row = {path = path, installed = installed and installed.version,
                     present = installed ~= nil, constraints = list}
        result.rows[#result.rows + 1] = row

        if not fits(installed) then
            local candidates = offers[path] or {}
            table.sort(candidates, function(a, b)
                local av, bv = a.version or '0', b.version or '0'
                local c = cmp(av, bv)
                if c ~= 0 then return c > 0 end
                return a.from < b.from
            end)
            local pick
            for _, cand in ipairs(candidates) do
                if fits(cand) then pick = cand break end
            end

            -- NEVER BACKWARDS: may this pick replace a newer installed copy?
            local backwards = pick and installed and installed.version
                and cmp(pick.version or '0', installed.version) < 0
            if backwards then
                local deliberate = false
                for _, c in ipairs(list) do
                    local r = deps.parseRange(c.range)
                    if (r.exact and cmp(installed.version, r.exact) ~= 0)
                        or (r.max and cmp(installed.version, r.max) >= 0)
                        or (opts.force and c.mod == opts.force) then
                        deliberate = true
                    end
                end
                if not deliberate then
                    row.action = 'newer'
                    table.insert(result.newer, {path = path, installed = installed.version, constraints = list})
                    pick = nil
                end
            end

            if row.action == 'newer' then
                -- kept as it is; reported by the caller
            elseif pick then
                row.sha256 = pick.sha256
                local direction = 'install'
                if installed then
                    direction = (installed.version and cmp(pick.version or '0', installed.version) < 0)
                        and 'downgrade' or 'update'
                end
                row.action, row.version, row.from = direction, pick.version, pick.from
                table.insert(result.fetch, {
                    path = path, url = pick.url, version = pick.version, sha256 = pick.sha256,
                    from = pick.from, installed = installed and installed.version,
                })
            else
                local detail = {}
                for _, c in ipairs(list) do
                    local ok, why = deps.satisfies(installed, c.range, cmp)
                    table.insert(detail, {mod = c.mod, range = c.range, why = not ok and why or nil})
                end
                row.action = 'conflict'
                table.insert(result.conflicts, {
                    path = path, installed = installed and installed.version, constraints = detail,
                })
                result.ok = false
            end
        else
            row.action = 'keep'
            --[[
                LOCALLY MODIFIED: the version is what the release ships, the
                bytes are not. Someone edited it - this repo is also somebody's
                game folder - so an update reports it and moves on. Only a
                reinstall (force), which is the explicit "give me the published
                copy back" button, replaces it.
            ]]
            local own
            for _, cand in ipairs(offers[path] or {}) do
                if not own or (cand.version and own.version and cmp(cand.version, own.version) > 0) then own = cand end
            end
            if opts.hashOf and own and own.sha256 and installed and installed.version
                and own.version and cmp(installed.version, own.version) == 0 then
                local actual = opts.hashOf(path)
                if actual and actual ~= own.sha256 then
                    row.action, row.sha256, row.version, row.from = 'modified', own.sha256, own.version, own.from
                    row.url = own.url
                end
            end
            --[[
                REINSTALL (opts.force = mod name): refetch that mod's OWN copy
                of a file that already fits - but only files it versions (a
                presence-only third-party file, a loaded DLL above all, is never
                replaced) and only when its copy still satisfies every installed
                mod. A shared library another mod needs newer stays as it is:
                a reinstall must not become a downgrade.
            ]]
            if opts.force then
                local own
                for _, cand in ipairs(offers[path] or {}) do
                    if cand.from == opts.force then own = cand end
                end
                if row.action == 'modified' then row.action = 'keep' end
                local ownRange
                for _, c in ipairs(list) do
                    if c.mod == opts.force then ownRange = c.range end
                end
                if own and ownRange and ownRange ~= '' and fits(own) then
                    row.action, row.version, row.from = 'reinstall', own.version, own.from
                    table.insert(result.fetch, {
                        path = path, url = own.url, version = own.version, sha256 = own.sha256,
                        from = own.from, installed = installed and installed.version, reinstall = true,
                    })
                end
            end
        end
        ::continue::
    end
    return result
end

--- One readable line per conflict, for the log and for chat.
function deps.describeConflict(c)
    local parts = {}
    for _, k in ipairs(c.constraints) do
        parts[#parts + 1] = ('%s needs %s'):format(k.mod, k.range ~= '' and k.range or 'it present')
    end
    return ('lib/%s (installed %s): %s - no available copy satisfies all of them')
        :format(c.path, tostring(c.installed or 'none'), table.concat(parts, ', '))
end

--- One readable line for a 'newer' row (plan.newer[i]).
function deps.describeNewer(n)
    local parts = {}
    for _, k in ipairs(n.constraints) do
        parts[#parts + 1] = ('%s asks for %s'):format(k.mod, k.range ~= '' and k.range or 'it present')
    end
    return ('lib/%s %s is newer than %s and says it dropped compatibility - kept, not downgraded')
        :format(n.path, tostring(n.installed), table.concat(parts, ', '))
end

-- ---------------------------------------------------------------------------
-- Applying a plan
-- ---------------------------------------------------------------------------
--[[
    applyPlan(items, cfg, onDone)

    items: {{url, target}} - absolute targets, installed in list order, so the
    caller puts libraries first and an entry script LAST (its swap is the
    commit point). Everything is staged to <target>.new, EVERY file is
    validated before ANY is installed, and a failed download or validation
    leaves the install untouched.

    Each item may carry `sha256`: the download must hash to it or the whole
    batch is discarded.

    cfg.log, cfg.validate(item, stagedPath) -> ok, why  (extra per-item checks,
    e.g. an entry must carry the advertised version)
    cfg.beforeInstall()  runs once everything has validated, before the first
                         install - where a caller persists "update in progress"
    cfg.timeoutMs        default 60000

    onDone(ok, message, installedCount)
]]
function deps.applyPlan(items, cfg, onDone)
    cfg = cfg or {}
    local log = cfg.log or DEFAULT_LOG
    if #items == 0 then onDone(true, 'nothing to do', 0) return end

    local total, arrived = #items, 0
    for _, item in ipairs(items) do
        item.staging = item.target .. '.new'
        os.remove(item.staging)
        local folder = item.target:match('^(.*)[\\/][^\\/]+$')
        if folder then createDirectory(folder) end
    end
    local timeoutMs = cfg.timeoutMs or 60000

    local function discard()
        for _, item in ipairs(items) do os.remove(item.staging) end
    end

    -- One thread owns the batch. A download that never reports completion
    -- (dead connection) ends the batch as a failure rather than leaving the
    -- mod halted forever.
    lua_thread.create(function()
        local waited = 0
        while arrived < total and waited < timeoutMs do
            wait(100)
            waited = waited + 100
        end
        if arrived < total then
            discard()
            onDone(false, ('timed out: %d of %d downloads arrived'):format(arrived, total), 0)
            return
        end
        wait(250) -- settle: status 6 fires before the handle closes

        local hashItems, hashPaths = {}, {}
        for _, item in ipairs(items) do
            local ok, why
            for _ = 1, 8 do
                ok, why = deps.validate(item.staging)
                if ok or (why ~= 'empty file' and why ~= 'unreadable') then break end
                wait(250)
            end
            if not ok then
                discard()
                onDone(false, ('%s failed validation (%s)'):format(item.url, tostring(why)), 0)
                return
            end
            if item.sha256 then
                hashItems[#hashItems + 1] = item
                hashPaths[#hashPaths + 1] = item.staging
            end
        end

        -- Hashing can be CPU-heavy, especially on the pure-Lua fallback; keep
        -- it off the game thread while preserving install decisions here.
        local hashes = hashStagedFiles(hashPaths)
        local hashIndex = 0
        for _, item in ipairs(items) do
            local ok, why = true, nil
            if item.sha256 then
                hashIndex = hashIndex + 1
                local actual = hashes[hashIndex]
                if not actual then
                    ok, why = false, 'cannot hash the download'
                elseif actual ~= item.sha256 then
                    ok, why = false, ('sha256 mismatch (got %s, expected %s)')
                        :format(actual:sub(1, 12), item.sha256:sub(1, 12))
                end
            end
            if ok and cfg.validate then ok, why = cfg.validate(item, item.staging) end
            if not ok then
                discard()
                onDone(false, ('%s failed validation (%s)'):format(item.url, tostring(why)), 0)
                return
            end
        end

        if cfg.beforeInstall then cfg.beforeInstall() end
        local count = 0
        for _, item in ipairs(items) do
            local ok, err = deps.installFile(item.staging, item.target)
            if not ok then
                discard()
                onDone(false, ('could not install %s (%s)'):format(item.target, tostring(err)), count)
                return
            end
            count = count + 1
            log('installed ' .. item.target)
        end
        onDone(true, 'installed', count)
    end)

    for _, item in ipairs(items) do
        log('downloading ' .. item.url)
        downloadUrlToFile(item.url, item.staging, function(_, status)
            if status == 6 and not item.arrived then
                item.arrived = true
                arrived = arrived + 1
            end
        end)
    end
end

-- ---------------------------------------------------------------------------
-- Startup sync and release install - what the mods call
-- ---------------------------------------------------------------------------
function readState(path)
    local text = path and readAll(path)
    if not text then return {} end
    local chunk = loadstring(text, '=syncstate')
    if not chunk then return {} end
    setfenv(chunk, {})
    local ok, t = pcall(chunk)
    return (ok and type(t) == 'table') and t or {}
end

function writeState(path, t)
    if path then writeAll(path, 'return ' .. serialize(t) .. '\n') end
end

--- The sync state file (loop guards, and what a caller wants to remember
--- across launches). Exported so a mod can record that it is running a build
--- newer than any release, which is what stops the manifest fetch retrying.
function deps.statePath(workDir)
    return (workDir or getWorkingDirectory()) .. '\\config\\akacross\\sync.lua'
end

function deps.readSyncState(workDir)
    return readState(deps.statePath(workDir))
end

function deps.writeSyncState(state, workDir)
    createDirectory((workDir or getWorkingDirectory()) .. '\\config\\akacross')
    writeState(deps.statePath(workDir), state)
end


--[[
    sync(cfg) -> true when a repair was started (the caller must stop loading:
    `function main() wait(-1) end return`)

    Runs BEFORE the caller's first require(). With this mod's manifest
    installed it resolves every installed mod's requirements and repairs what
    is missing, stale or incompatible, then reloads. Conflicts are logged and
    left alone - the mod still tries to start.

    Without a manifest for the RUNNING version (a working copy, or an entry
    that arrived through an old single-file updater) it first fetches the
    manifest for this exact version - the branch copy when its version
    matches (it may carry maintainer edits), else the release tag's - and
    reloads. If neither is reachable it falls back to selfHeal (missing files
    only) when the caller passed `files`/`baseUrl`.

    cfg:
        label, mod, version          REQUIRED
        workDir                      default getWorkingDirectory()
        reload                       REQUIRED function
        manifestUrls                 {branch url, tag url} for lib/<mod>/manifest.lua
        files, baseUrl, markerDir, reinstallUrl   selfHeal fallback
        log                          default print
]]
function deps.sync(cfg)
    assert(cfg and cfg.label and cfg.mod and cfg.version and cfg.reload,
        'akacross.deps.sync: label, mod, version and reload are required')
    if type(lua_thread) ~= 'table' or type(downloadUrlToFile) ~= 'function' then
        return false
    end
    local log = cfg.log or DEFAULT_LOG
    local function say(fmt, ...) log(('[%s] ' .. fmt):format(cfg.label, ...)) end
    local workDir = cfg.workDir or getWorkingDirectory()
    local libDir = workDir .. '\\lib\\'
    local stateDir = workDir .. '\\config\\akacross'
    local statePath = stateDir .. '\\sync.lua'
    local manifestPath = libDir .. cfg.mod .. '\\manifest.lua'

    local own = deps.loadManifest(manifestPath)
    if not own or own.version ~= cfg.version then
        local state = readState(statePath)
        local key = 'manifest:' .. cfg.mod
        local urls = cfg.manifestUrls or {}
        if #urls > 0 and state[key] ~= cfg.version then
            state[key] = cfg.version
            createDirectory(stateDir)
            writeState(statePath, state)
            say('no manifest for %s %s - fetching it', cfg.mod, cfg.version)
            local function try(i)
                if not urls[i] then
                    say('could not fetch a manifest for %s; repairing missing files only', cfg.version)
                    cfg.reload()
                    return
                end
                local staging = manifestPath .. '.new'
                createDirectory(libDir .. cfg.mod)
                os.remove(staging)
                local arrived = false
                downloadUrlToFile(urls[i], staging, function(_, status)
                    if status == 6 then arrived = true end
                end)
                -- A download that never completes (no connection) must fall
                -- through to the next URL, not leave the mod halted forever.
                lua_thread.create(function()
                    local waited = 0
                    while not arrived and waited < 8000 do
                        wait(100)
                        waited = waited + 100
                    end
                    if arrived then wait(250) end
                    local m = arrived and deps.loadManifest(staging)
                    if m and m.mod == cfg.mod and m.version == cfg.version then
                        deps.installFile(staging, manifestPath)
                        say('manifest %s %s installed - reloading', cfg.mod, cfg.version)
                        cfg.reload()
                    else
                        os.remove(staging)
                        try(i + 1)
                    end
                end)
            end
            try(1)
            return true
        end
        if cfg.files and cfg.baseUrl and cfg.markerDir then
            return deps.selfHeal(cfg)
        end
        return false
    end

    local state0 = readState(statePath)
    if state0['manifest:' .. cfg.mod] then
        state0['manifest:' .. cfg.mod] = nil
        writeState(statePath, state0)
    end

    local manifests = deps.installedManifests(workDir)
    local found = false
    for _, m in ipairs(manifests) do if m.mod == cfg.mod then found = true end end
    if not found then manifests[#manifests + 1] = own end

    local plan = deps.plan(manifests, {
        libDir = libDir,
        owner = cfg.mod,
        hashOf = function(path) return deps.fileHash(libDir .. path:gsub('/', '\\'), workDir) end,
    })
    deps.flushHashCache()
    for _, c in ipairs(plan.conflicts) do say('conflict: %s', deps.describeConflict(c)) end
    for _, row in ipairs(plan.rows) do
        if row.action == 'modified' then
            say('lib/%s is modified locally (not %s as published) - left alone; Reinstall replaces it', row.path, tostring(row.version))
        end
    end
    for _, n in ipairs(plan.newer) do say('%s', deps.describeNewer(n)) end

    -- Loop guard: the same URL twice in a row means the served copy did not
    -- fix it (a maintainer edit gone wrong, or a cached old file). A file that
    -- is satisfied again clears its record, so a later problem retries.
    local state = readState(statePath)
    local pendingPaths, cleared = {}, false
    for _, f in ipairs(plan.fetch) do pendingPaths['file:' .. f.path] = true end
    for key in pairs(state) do
        if key:find('^file:') and not pendingPaths[key] then state[key] = nil; cleared = true end
    end
    if cleared then writeState(statePath, state) end
    if #plan.fetch == 0 then return false end

    local items, attempted = {}, {}
    for _, f in ipairs(plan.fetch) do
        if state['file:' .. f.path] == f.url then
            say('lib/%s is still unsuitable after fetching %s - not retrying', f.path, f.url)
        else
            items[#items + 1] = {url = f.url, target = libDir .. f.path:gsub('/', '\\'), path = f.path, sha256 = f.sha256}
            attempted[#attempted + 1] = f
            say('lib/%s %s -> %s (for %s)', f.path, tostring(f.installed or 'missing'), tostring(f.version), f.from)
        end
    end
    if #items == 0 then return false end
    for _, f in ipairs(attempted) do state['file:' .. f.path] = f.url end
    createDirectory(stateDir)
    writeState(statePath, state)

    deps.applyPlan(items, {log = function(s) say('%s', s) end}, function(ok, message)
        if ok then
            say('libraries repaired - reloading')
            cfg.reload()
        else
            say('repair failed: %s', message)
        end
    end)
    return true
end

--[[
    prepare(cfg) -> modules, report, repairing

    Shared entry-point startup policy. Callers provide only release data and
    their dependency manifest; this function owns the repeated "sync first,
    then load" control flow. When `repairing` is true the caller must park its
    main coroutine because sync will reload the script after the repair.

    cfg accepts every deps.sync option plus:
        dependencies   REQUIRED  manifest passed to deps.load
        loadOptions              optional deps.load options; label defaults
                                 to cfg.label
]]
function deps.prepare(cfg)
    assert(cfg and cfg.dependencies,
        'akacross.deps.prepare: dependencies are required')

    if deps.sync(cfg) then return nil, nil, true end

    local loadOptions = cfg.loadOptions or {}
    if loadOptions.label == nil then loadOptions.label = cfg.label end
    local modules, report = deps.load(cfg.dependencies, loadOptions)
    return modules, report, false
end

--[[
    ASSETS (0.7.0) - the big binary files a mod draws with: autobind's skin
    atlas, fastmap's map DDS set, hud's weapon icons.

    They were fetched only when MISSING, so a republished atlas never reached
    an existing install - the failure the fastmap icon-atlas change ran into,
    where a new DDS layout needs the new DDS. Here they are manifest entries
    like any other file, keyed by their path under resource/, with a hash and a
    size, and the hash is what decides: a changed hash is a changed asset and it
    is fetched again.

    TWO DIFFERENCES FROM LIBRARIES. An asset's hash mismatch means the
    published file CHANGED (nobody hand-edits a 19 MB atlas), so it updates
    rather than being reported as locally modified. And an asset may be `lazy`:
    the skin atlas is 19 MB and is only needed when the Skins window is first
    opened, so startup plans it but does not fetch it until something asks.

    planAssets(manifest, cfg) -> {rows, fetch, bytes}
      cfg.resourceDir  where a path resolves (default <workdir>\resource\)
      cfg.includeLazy  plan lazy assets as fetchable too
      cfg.only         a single path to consider (the lazy on-demand case)
      cfg.hashOf(path) installed hash, defaults to the cached file hash
]]
function deps.planAssets(manifest, cfg)
    cfg = cfg or {}
    local m = deps.checkManifest(manifest)
    local result = {rows = {}, fetch = {}, bytes = 0}
    if not m or type(m.assets) ~= 'table' then return result end
    local workDir = cfg.workDir or getWorkingDirectory()
    local resourceDir = cfg.resourceDir or (workDir .. '\\resource\\')
    local hashOf = cfg.hashOf or function(path)
        return deps.fileHash(resourceDir .. path:gsub('/', '\\'), workDir)
    end

    local paths = {}
    for path in pairs(m.assets) do paths[#paths + 1] = path end
    table.sort(paths)

    for _, path in ipairs(paths) do
        if not cfg.only or cfg.only == path then
            local asset = m.assets[path]
            local target = resourceDir .. path:gsub('/', '\\')
            local present = not deps.missingOrEmpty(target)
            local row = {path = path, lazy = asset.lazy and true or false,
                         size = asset.size, sha256 = asset.sha256, url = asset.url, present = present}
            local wanted
            if not present then
                row.action, wanted = 'install', true
            elseif asset.sha256 and hashOf(path) ~= asset.sha256 then
                row.action, wanted = 'update', true
            else
                row.action = 'keep'
            end
            result.rows[#result.rows + 1] = row
            if wanted and (cfg.includeLazy or cfg.only or not asset.lazy) then
                result.fetch[#result.fetch + 1] = {
                    path = path, url = asset.url, target = target, sha256 = asset.sha256,
                    size = asset.size, fallback = asset.fallback, asset = true,
                }
                result.bytes = result.bytes + (tonumber(asset.size) or 0)
            end
        end
    end
    --[[
        PERSIST WHAT THIS PASS HASHED, here rather than at the call sites.

        Hashing an asset is the expensive thing this function does - the skin
        atlas is 22 MB, read whole - and fileHash only keeps the result if
        somebody writes the cache back. planRelease and sync each flush at the
        end of themselves for exactly that reason; planAssets was the one that
        left it to its caller, and of the two callers only ensureAssets
        remembered. The other is the update window's preview, which runs on
        the RENDER THREAD, so every session re-hashed the atlas the first time
        that page was opened and then threw the answer away.

        Free when nothing was hashed: flushHashCache returns immediately
        unless the cache is dirty, which an injected cfg.hashOf never makes it.
    ]]
    deps.flushHashCache()
    return result
end

--[[
    ensureAssets(manifest, cfg, onDone) - fetch what planAssets asks for.

    onDone(ok, message, count). A fallback (the PNG beside a DDS) is tried once
    for an entry whose primary download fails, which is what the old
    replace=false + fallbackUrl pair did.

    onDone is NEVER called before ensureAssets returns. With nothing to fetch it
    still runs on its own lua_thread after the same settle as akacross.updater's
    fetch, so a caller sees one callback timing whatever the disk holds. hud
    1.4.50 called initializeHud() from it: the synchronous answer moved that
    from 250 ms later on its own thread into main() itself, and the game
    crashed in lua51.dll on every spawn on Horizon (2026-10-08, bisected to hud).
]]
local NOTHING_SETTLE_MS = 250

function deps.ensureAssets(manifest, cfg, onDone)
    cfg = cfg or {}
    onDone = onDone or function() end
    -- planAssets flushes its own hash cache now, like planRelease does.
    local plan = deps.planAssets(manifest, cfg)
    if #plan.fetch == 0 then
        if type(lua_thread) == 'table' and lua_thread.create then
            lua_thread.create(function()
                wait(NOTHING_SETTLE_MS)
                onDone(true, 'nothing to fetch', 0)
            end)
        else
            onDone(true, 'nothing to fetch', 0)   -- a host test: no scheduler
        end
        return
    end

    local items = {}
    for _, f in ipairs(plan.fetch) do
        items[#items + 1] = {url = f.url, target = f.target, sha256 = f.sha256, asset = f}
    end
    deps.applyPlan(items, {log = cfg.log, timeoutMs = cfg.timeoutMs or 300000}, function(ok, message, count)
        if ok then onDone(true, message, count) return end
        -- one retry on the fallback variant (DDS -> PNG), if any entry has one
        local retry = {}
        local workDir = cfg.workDir or getWorkingDirectory()
        local resourceDir = cfg.resourceDir or (workDir .. '\\resource\\')
        for _, f in ipairs(plan.fetch) do
            if f.fallback then
                retry[#retry + 1] = {url = f.fallback.url, sha256 = f.fallback.sha256,
                    target = resourceDir .. tostring(f.fallback.path):gsub('/', '\\')}
            end
        end
        if #retry == 0 then onDone(false, message, count) return end
        deps.applyPlan(retry, {log = cfg.log, timeoutMs = cfg.timeoutMs or 300000}, function(ok2, msg2, n2)
            onDone(ok2, ok2 and 'installed the fallback variant' or msg2, n2)
        end)
    end)
end

--[[
    syncAssets(cfg, onDone) -> true when it ran, false when there is nothing
    to work from (BOOT-5).

    The call every mod with ASSETS makes, at startup and for a lazy asset on
    first use: the installed release's manifest (lib/<mod>/manifest.lua) says
    what each asset should hash to, and ensureAssets fetches what is missing or
    REPUBLISHED. False - a working copy, a release without assets in its
    manifest, or `only` naming an asset it does not list - means the caller
    keeps its fetch-when-missing fallback. autobind carried this as its own
    syncAssets; fastmap, hud and hitinformer fetched missing files only.

      cfg.mod          the mod id (lib/<mod>/manifest.lua), or cfg.manifest
      cfg.version      the running version; default thisScript().version
      cfg.only         one asset path (the lazy, on-demand case)

    A manifest for ANOTHER version is not this release's and is not used
    (false, and an info line saying so): its hashes describe that release's assets.
    A working copy at 0.2.3 still holding the 0.1.9 release's manifest
    rejected fastmap's current sa_map.dds every start, and fetched the
    published one and then the PNG fallback again on every launch. deps.sync
    reads a version mismatch the same way. With no version to compare (a host
    test, or moondev's '') the manifest is used as before.
      cfg.includeLazy  lazy assets too
      cfg.resourceDir, cfg.workDir, cfg.log, cfg.timeoutMs - as ensureAssets
    onDone(ok, message, count)
]]
function deps.syncAssets(cfg, onDone)
    cfg = cfg or {}
    local workDir = cfg.workDir or getWorkingDirectory()
    local m = cfg.manifest
    if not m and cfg.mod then
        m = deps.loadManifest(workDir .. '\\lib\\' .. cfg.mod .. '\\manifest.lua')
    end
    m = m and deps.checkManifest(m)
    if not (m and type(m.assets) == 'table' and next(m.assets)) then return false end
    local running = cfg.version
    if running == nil and type(thisScript) == 'function' then
        -- a userdata in MoonLoader (LuaScript), not a table: index it, guarded
        local ok, v = pcall(function() return thisScript().version end)
        running = ok and v or nil
    end
    if type(running) == 'string' and running ~= '' and m.version ~= running then
        local log = cfg.log or DEFAULT_LOG
        -- worded to read as INFO (akacross.log guesses the level from words, and
        -- "missing" is a warn word): a working copy says this on every start
        log(('manifest is for %s %s, running %s - fetching only absent files')
            :format(tostring(m.mod), tostring(m.version), running))
        return false
    end
    if cfg.only and not m.assets[cfg.only] then return false end
    deps.ensureAssets(m, cfg, onDone)
    return true
end

--[[
    planRelease(cfg) -> plan with `rows` for every file (what an update or a
    reinstall of cfg.manifest would do), for an update window to SHOW before
    anything runs. Same cfg as installRelease; cfg.force reinstalls.
]]
function deps.planRelease(cfg)
    local release, bad = deps.checkManifest(cfg.manifest)
    if not release then
        return {ok = false, invalid = bad, rows = {}, fetch = {}, conflicts = {}}
    end
    local workDir = cfg.workDir or getWorkingDirectory()
    local manifests = cfg.others or deps.installedManifests(workDir, cfg.mod)
    local list = {}
    for i, m in ipairs(manifests) do list[i] = m end
    list[#list + 1] = cfg.downgrade and deps.pinOwnFiles(release) or release
    local libDir = workDir .. '\\lib\\'
    local plan = deps.plan(list, {
        libDir = libDir,
        owner = cfg.mod,
        readMeta = cfg.readMeta,
        hashOf = cfg.hashOf or function(path)
            return deps.fileHash(libDir .. path:gsub('/', '\\'), workDir)
        end,
        force = cfg.force and cfg.mod or nil,
    })
    deps.flushHashCache()
    return plan
end

--[[
    pinOwnFiles(manifest) -> a copy whose requirements on the mod's OWN files
    (lib/<mod>/...) are EXACT rather than "at least".

    For going BACKWARDS. An entry and its own modules are one set versioned by
    the release; "at least" would keep the newer modules a later release
    installed and run an older entry against them, which is the failure the
    whole manifest exists to prevent. Shared akacross libraries keep `>=`: they
    do have a compatibility contract, and downgrading one could break another
    installed mod.
]]
function deps.pinOwnFiles(manifest)
    local own = manifest.mod .. '/'
    local copy = {}
    for k, v in pairs(manifest) do copy[k] = v end
    copy.requires = {}
    for path, range in pairs(manifest.requires) do
        local file = manifest.files[path]
        if path:sub(1, #own) == own and file and file.version then
            copy.requires[path] = '=' .. file.version
        else
            copy.requires[path] = range
        end
    end
    return copy
end

--[[
    installRelease(cfg, onDone) - an update, for every mod.

    cfg.manifest   the NEW release's manifest (update.json `modules`, decoded)
    cfg.mod, cfg.scriptPath, cfg.workDir, cfg.log, cfg.beforeInstall
    cfg.force      REINSTALL: also refetch this mod's own files that already
                   fit (see plan); the entry is always refetched
    cfg.downgrade  going back to an older release: this mod's own files are
                   pinned to that release's copies (see pinOwnFiles)

    Plans against every OTHER installed mod plus the new manifest, refuses on a
    conflict (naming it), then stages the libraries, the new manifest.lua and
    the entry together; the entry installs last. onDone(ok, message).
]]
function deps.installRelease(cfg, onDone)
    local m, bad = deps.checkManifest(cfg.manifest)
    if not m then onDone(false, 'invalid release manifest: ' .. tostring(bad)) return end
    if m.mod ~= cfg.mod then onDone(false, 'manifest is for ' .. m.mod) return end
    if not m.entryUrl then onDone(false, 'manifest has no entryUrl') return end

    local plan = deps.planRelease(cfg)
    local workDir = cfg.workDir or getWorkingDirectory()
    local libDir = workDir .. '\\lib\\'
    if not plan.ok then
        local lines = {}
        for _, c in ipairs(plan.conflicts) do lines[#lines + 1] = deps.describeConflict(c) end
        onDone(false, 'the update cannot be installed without breaking a requirement: ' .. table.concat(lines, '; '))
        return
    end

    local items = {}
    for _, f in ipairs(plan.fetch) do
        items[#items + 1] = {url = f.url, target = libDir .. f.path:gsub('/', '\\'), sha256 = f.sha256}
    end
    items[#items + 1] = {url = m.entryUrl, target = cfg.scriptPath, entry = true, sha256 = m.entrySha256}

    deps.applyPlan(items, {
        log = cfg.log,
        beforeInstall = cfg.beforeInstall,
        validate = function(item, staged)
            if not item.entry then return true end
            local text = readAll(staged) or ''
            if not text:find(m.version, 1, true) then return false, 'entry does not carry ' .. m.version end
            return true
        end,
    }, function(ok, message, count)
        if ok then
            createDirectory(libDir .. cfg.mod)
            deps.writeManifest(libDir .. cfg.mod .. '\\manifest.lua', m)
        end
        onDone(ok, message, count)
    end)
end

return deps
