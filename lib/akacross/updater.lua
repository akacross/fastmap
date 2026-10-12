--[[
    akacross.updater - the self-update cycle, shared.

    WHY IT EXISTS
    -------------
    hud and reports had each grown their own copy of the same three things:

      1. fetch a `version: X` file, compare it against the running version,
         and raise something if it is newer;
      2. download the new script to a staging path, check the bytes are a Lua
         file that PARSES, and only then replace the live one;
      3. a batch file downloader with a completion callback, used for the
         version file, for the script, and for a mod's assets.

    They were not the same copy. hud's version pattern was `version: (.+)` -
    which captures trailing whitespace and a newline; reports' was
    `version:%s*([%w%.%-]+)`. hud's batch downloader counted with a shared
    `callbackCalled` flag; reports' called `lua_thread.create` and slept 250 ms
    to let the handle flush, which hud's did not, so hud could validate a file
    the downloader had not finished writing.

    Both behaviours are here, and the safe one won each time.

    WHAT THIS IS NOT
    ----------------
    Not a library-installer. `akacross.deps.newInstaller` already fetches and
    validates lib/ and resource files against a manifest, and this delegates to
    `deps.validate` / `deps.installFile` rather than re-implementing them. What
    it adds is the part deps has no opinion about: the SCRIPT'S OWN version,
    the prompt, and replacing a running file with a newer one.

    THE HAZARD IT EXISTS TO CLOSE
    -----------------------------
    hud used to download straight over the live script and reload. Anything
    that is not the new script - a truncated transfer, a 404 page, the repo
    serving HTML - therefore replaced a working install with rubbish, and the
    reload then failed with a parse error on a file the user no longer had a
    copy of. akacross.downloads records the same class of bug from the other
    direction: "the script updater could then delete the live script and rename
    a file that was never downloaded".

    So: stage, validate, install. The live script is only ever at risk for as
    long as the copy takes, and only after the bytes have been proven to parse.

    USAGE

        local updater = require('akacross.updater').new{
            label      = 'HUD',
            scriptPath = thisScriptRef.path,
            version    = thisScriptRef.version,
            versionUrl = function() return url end,   -- or a plain string
            scriptUrl  = function() return url end,
            versionFile = workingDir .. '\\temp\\hud.txt',
            reload     = function() thisScriptRef:reload() end,
            say        = formattedAddChatMessage,
            onAvailable = function(remote) ... end,   -- raise your prompt
            onBegin     = function() ... end,         -- persist updateInProgress
            onFail      = function(why) ... end,
            -- 0.2.0, optional: a release manifest. With it an update installs
            -- the entry AND every library the new release needs (see
            -- akacross.deps TIER 2); without it, or when it cannot be
            -- fetched, only the entry is replaced, as before.
            mod         = 'hud',
            manifestUrl = function() return updateJsonUrl end,
        }

        updater:check(announce)   -- announce = also say "up to date"
        updater:install()         -- what the prompt's Confirm calls
]]

local M = { _VERSION = '0.3.1' }  -- 0.3.1: /<cmd> version (META-4): the version and its changes
-- The default for this library's `log` option: the script's logger
-- (akacross.log, level read from each line's words), or print without it.
local DEFAULT_LOG do
    local ok, logM = pcall(require, 'akacross.log')
    DEFAULT_LOG = (ok and type(logM) == 'table' and logM.scope) and logM.scope('update').line or print
end

local Updater = {}
Updater.__index = Updater

local function resolve(v)
    if type(v) == 'function' then
        local ok, result = pcall(v)
        return ok and result or nil
    end
    return v
end

function M.new(cfg)
    assert(cfg and cfg.scriptPath and cfg.version and cfg.reload,
           'akacross.updater: scriptPath, version and reload are required')
    return setmetatable({
        label       = cfg.label or 'updater',
        scriptPath  = cfg.scriptPath,
        version     = cfg.version,
        versionUrl  = cfg.versionUrl,
        scriptUrl   = cfg.scriptUrl,
        versionFile = cfg.versionFile,
        reload      = cfg.reload,
        say         = cfg.say or function() end,
        log         = cfg.log or DEFAULT_LOG,
        onAvailable = cfg.onAvailable or function() end,
        onBegin     = cfg.onBegin or function() end,
        onFail      = cfg.onFail or function() end,
        mod         = cfg.mod,
        manifestUrl = cfg.manifestUrl,
        decodeJson  = cfg.decodeJson,
        pending     = nil,
        release     = nil,   -- the pending release's manifest, when it had one
    }, Updater)
end

-- ---------------------------------------------------------------------------
-- The batch downloader
-- ---------------------------------------------------------------------------
--[[
    fetch(files, onComplete)

    files: {{url =, path =, replace =}}. A file that already exists is skipped
    unless `replace` is set, which is what makes this usable for assets that
    only need fetching once.

    onComplete(startedAnything).

    TWO ORDERING HAZARDS, both of which were live bugs in one copy or the
    other:

    1. The batch is counted BEFORE any download starts. A callback that fires
       synchronously - a tiny or cached file - must not zero the counter while
       later files are still unqueued.

    2. The completion callback runs after a SETTLE WAIT. MoonLoader fires
       STATUS_ENDDOWNLOADDATA before the downloader flushes and closes the
       file, so a caller that reads or validates in-callback can see zero
       bytes. hud's copy had no settle and did exactly that; reports' had one.
]]
local SETTLE_MS = 250

function M.fetch(files, onComplete)
    local pending, started, done = 0, false, false

    local function finish()
        if done then return end
        done = true
        if not onComplete then return end
        -- Settle even on the nothing-to-do path, so a caller cannot observe
        -- two different callback timings depending on the cache.
        if type(lua_thread) == 'table' then
            lua_thread.create(function()
                wait(SETTLE_MS)
                onComplete(started)
            end)
        else
            onComplete(started)
        end
    end

    -- Count first, queue second.
    local queue = {}
    for _, file in ipairs(files) do
        if not doesFileExist(file.path) or file.replace then
            queue[#queue + 1] = file
        end
    end
    pending, started = #queue, #queue > 0
    if pending == 0 then finish() return end

    for _, file in ipairs(queue) do
        local folder = file.path:match('^(.*)[\\/][^\\/]+$')
        if folder and #folder > 0 then createDirectory(folder) end
        downloadUrlToFile(file.url, file.path, function(_, status)
            if status == 6 then          -- STATUS_ENDDOWNLOADDATA
                pending = pending - 1
                if pending <= 0 then finish() end
            end
        end)
    end
end

--- Instance form, so a caller that already holds an updater does not also have
--- to reach for the module table.
function Updater:fetch(files, onComplete)
    return M.fetch(files, onComplete)
end

-- ---------------------------------------------------------------------------
-- The version check
-- ---------------------------------------------------------------------------
--[[
    The pattern is `version:%s*([%w%.%-]+)`, which is reports' rather than
    hud's `version: (.+)`.

    `(.+)` is greedy to end of line and captures the trailing carriage return a
    file written on Windows carries, so the comparison ran against "1.4.38\\r".
    compareVersions parses digits out with gmatch so it happened to survive
    that - but the string is also what gets shown to the user, and "Version
    1.4.38\\r is available" is a bug waiting for a different consumer.
]]
local VERSION_PATTERN = 'version:%s*([%w%.%-]+)'

--- The newest version seen by the last check, or nil.
function Updater:pendingVersion() return self.pending end

--[[
    check(announce)

    Fetches the version file and compares. `announce` also reports the
    up-to-date case, which is what a user-typed /<mod> update wants and a
    silent check at startup does not.
]]
function Updater:check(announce)
    local manifestUrl = resolve(self.manifestUrl)
    local decode = self.decodeJson or decodeJson
    if manifestUrl and self.mod and self.versionFile and type(decode) == 'function' then
        local path = self.versionFile .. '.update.json'
        local deps = require('akacross.deps')
        M.fetch({{url = manifestUrl, path = path, replace = true}}, function(started)
            local file = started and io.open(path, 'r')
            local content = file and file:read('*a')
            if file then file:close() end
            -- Scratch: read once, parsed into self.release. 0.2.2 and earlier
            -- left <versionFile>.update.json in every mod's config folder.
            os.remove(path)
            -- Only hand JSON to decodeJson. A missing repo or a bot check
            -- answers with an HTML page, and MoonLoader logs CJSON's parse
            -- failure as an [exception] even inside pcall (0.2.1 did, on
            -- every launch of a mod whose repo was not published yet).
            local okDecode, data = false, nil
            if type(content) == 'string' and content:match('^%s*{') then
                okDecode, data = pcall(decode, content)
            end
            local release = okDecode and type(data) == 'table' and type(data.modules) == 'table'
                and deps.checkManifest(data.modules)
            if not (release and release.mod == self.mod and type(release.version) == 'string') then
                -- No usable manifest (an older release branch): the plain
                -- version file still works.
                return self:checkVersionFile(announce)
            end
            if deps.compareVersions(self.version, release.version) < 0 then
                self.pending, self.release = release.version, release
                self.onAvailable(release.version)
            elseif announce then
                self.say(('Up to date (%s).'):format(self.version))
            end
        end)
        return
    end
    return self:checkVersionFile(announce)
end

function Updater:checkVersionFile(announce)
    local url = resolve(self.versionUrl)
    local path = self.versionFile
    if not (url and path) then return end

    local deps = require('akacross.deps')

    M.fetch({{url = url, path = path, replace = true}}, function(started)
        if not started then
            if announce then self.say('Could not reach the update server.') end
            return
        end
        local file = io.open(path, 'r')
        if not file then
            if announce then self.say('Could not read the version file.') end
            return
        end
        local content = file:read('*a')
        file:close()
        os.remove(path)   -- scratch too: the version lives in self.pending

        local remote = content and content:match(VERSION_PATTERN)
        if not remote then
            if announce then self.say('The version file did not name a version.') end
            return
        end

        if deps.compareVersions(self.version, remote) < 0 then
            self.pending = remote
            self.onAvailable(remote)
        elseif announce then
            self.say(('Up to date (%s).'):format(self.version))
        end
    end)
end

-- ---------------------------------------------------------------------------
-- The install
-- ---------------------------------------------------------------------------
--[[
    install()

    Stage to `<script>.new`, validate, install, reload.

    `onBegin` fires only once the bytes have been proven, because it is where a
    caller persists `updateInProgress` - and setting that flag for a download
    that then turns out to be a 404 page leaves the mod claiming an update is
    running that never started.

    installFile falls back to a byte copy: os.rename fails under Wine while any
    handle is still on either file.
]]
function Updater:install()
    local deps = require('akacross.deps')
    if self.release and deps.installRelease then
        self.say(('Downloading %s %s and the libraries it needs...'):format(self.label, self.release.version))
        deps.installRelease({
            manifest = self.release,
            mod = self.mod,
            scriptPath = self.scriptPath,
            log = self.log,
            beforeInstall = function() self.onBegin() end,
        }, function(ok, message, count)
            if not ok then
                self.onFail(message)
                self.say(('Update failed: %s. Your copy is untouched.'):format(tostring(message)))
                return
            end
            self.say(('Update installed (%d file(s)). Reloading the script now.'):format(count or 0))
            self.reload()
        end)
        return
    end

    local url = resolve(self.scriptUrl)
    if not url then
        self.onFail('no update URL')
        return
    end

    local staging = self.scriptPath .. '.new'
    os.remove(staging)

    M.fetch({{url = url, path = staging, replace = true}}, function(started)
        if not started then
            self.onFail('nothing was downloaded')
            self.say('Update failed: nothing was downloaded.')
            return
        end

        local valid, why = deps.validate(staging)
        if not valid then
            os.remove(staging)
            self.onFail(why)
            self.say(('Update failed: %s. Your copy is untouched.'):format(tostring(why)))
            return
        end

        -- Only now is the live script at risk, and only for as long as the
        -- copy takes.
        self.onBegin()

        local installed, err = deps.installFile(staging, self.scriptPath)
        if not installed then
            self.onFail(err)
            self.say(('Update failed to install: %s'):format(tostring(err)))
            return
        end

        self.say('Update downloaded successfully. Reloading the script now.')
        self.reload()
    end)
end

-- ===========================================================================
-- THE RELEASE FLOW (0.3.0) - UPD-1..3, once
-- ===========================================================================
--[[
    Every mod used to carry its own copy of the same twenty lines around new():
    an offer flag, an installWhenFound flag, a banner, a startup check, a typed
    `/<cmd> update`, and a post-update line - where it had them at all. Two
    mods had none, radio installed without asking, and autobind had a whole
    update system of its own: main/beta channels that switch themselves, an
    "ahead" state with an opt-in downgrade, Reinstall, a per-file plan shown
    before anything runs, an integrity check, and the published changelog.

    All of that is here now, for every mod:

        local release = updaterM.release{label = 'Driving', mod = MOD_ID,
            version = scriptVersion, scriptPath = thisScriptRef.path,
            repo = REPO_URL, say = formattedAddChatMessage, log = log,
            toast = function(text, kind) notification.Notification(...) end,
            reload = function() thisScriptRef:reload() end}
        release:register(cfg)                      -- config/<mod>/update.json, before cfg:load()
        release:start()                            -- main(), once SA-MP is up
        if release:command(params) then return end -- /<cmd> update
        -- the UI half is akacross.update_ui (banner, Interface section, window)

    WHAT IT FETCHES: <repo>/-/raw/<branch>/update.json (the release manifest
    under `modules`, written by lib/akacross/test/manifest.lua --update-json;
    autobind's adds version/lastversion/date/time/updatedBy/timestamp/
    commitURL/files), else <repo>/-/raw/<branch>/<entry>.txt (`version: X`,
    entry-only updates). A repo serving neither stays silent unless asked.

    STATUS: idle | checking | failed | up_to_date | new_version |
    beta_version | outdated (below the release's `lastversion`) | ahead (the
    installed build is newer than the channel's release: a development copy,
    or a beta build with Beta off).

    OFFER ONLY. A check never installs. The startup check (state.checkForUpdates,
    off by default) and Check now OFFER: a chat line, a toast and the banner.
    Installing takes the banner or window's Install, or a typed
    `/<cmd> update`, whose installWhenFound is cleared as soon as a check
    answers so it cannot carry over into a check nobody typed.
]]

local function depsModule()
    local ok, deps = pcall(require, 'akacross.deps')
    return ok and type(deps) == 'table' and deps or nil
end

local function cmpVersions(a, b)
    local deps = depsModule()
    if deps and deps.compareVersions then return deps.compareVersions(a, b) end
    return (a == b) and 0 or ((tostring(a) < tostring(b)) and -1 or 1)
end

local Release = {}
Release.__index = Release

local STATE_DEFAULTS = {checkForUpdates = false, beta = false, branch = '', lastVersion = '', updateInProgress = false}

--- release{label, mod, version, scriptPath, repo, entry, channels,
--- defaultBranch, command, say, toast, log, reload, changeLog, onChannel,
--- beforeInstall, legacy} -> the mod's release flow. See above. `legacy` ->
--- {beta, updateInProgress, lastVersion, branch}: read once, when
--- update.json is first written (what the mod kept before 0.3.0).
function M.release(o)
    assert(type(o) == 'table' and o.mod and o.version and o.scriptPath and o.repo and o.reload,
           'akacross.updater.release: mod, version, scriptPath, repo and reload are required')
    local entry = o.entry or (o.scriptPath:match('[^\\/]+$') or (o.mod .. '.lua')):gsub('^!', '')
    local channels = o.channels or {'main'}
    local state = {}
    for k, v in pairs(STATE_DEFAULTS) do state[k] = v end
    state.branch = o.defaultBranch or channels[1]
    local r = setmetatable({
        o = o, label = o.label or o.mod, mod = o.mod, version = o.version,
        entry = entry, channels = channels, state = state,
        status = 'idle', content = nil, offered = nil, installWhenFound = false,
        channelVersions = {}, planCache = {}, changelogState = {status = 'idle'},
        say = o.say or function() end,
        toast = o.toast or function() end,
        log = o.log,
    }, Release)
    -- the entry-only path (a repo with a version file and no manifest)
    r.updater = M.new{
        label = r.label, scriptPath = o.scriptPath, version = o.version,
        versionUrl = function() return r:url(entry:gsub('%.lua$', '') .. '.txt') end,
        scriptUrl = function() return r:url(entry) end,
        versionFile = r:scratch('version.txt'),
        reload = o.reload, say = r.say,
        onBegin = function() r:beforeInstall() end,
        onFail = function() r:installFailed() end,
    }
    return r
end

local function logf(r, level, fmt, ...)
    local log = r.log
    if log and log[level] then log[level](fmt, ...) end
end

function Release:scratch(name)
    local wd = type(getWorkingDirectory) == 'function' and getWorkingDirectory() or '.'
    return ('%s\\config\\%s\\%s'):format(wd, self.mod, name)
end

--- config/<mod>/update.json: the startup-check toggle, Beta, the channel and
--- the post-update notice's lastVersion/updateInProgress. Before cfg:load().
function Release:register(cfg)
    self.cfg = cfg
    cfg:register('update', self.state, {schema = {version = 1}})
    return self
end

function Release:save()
    if self.cfg then pcall(self.cfg.save, self.cfg, 'update') end
end

function Release:hasChannel(name)
    for _, c in ipairs(self.channels) do if c == name then return true end end
    return false
end

--- The channel in use (a branch of the repo).
function Release:branch()
    local b = self.state.branch
    if type(b) == 'string' and self:hasChannel(b) then return b end
    return self.o.defaultBranch or self.channels[1]
end

function Release:setBranch(branch)
    if not self:hasChannel(branch) or branch == self.state.branch then return end
    self.state.branch = branch
    self:save()
    self.planCache = {}
    if self.o.onChannel then pcall(self.o.onChannel, branch) end
end

function Release:branchUrl(branch) return ('%s/-/raw/%s/'):format(self.o.repo, branch or self:branch()) end
function Release:url(name) return self:branchUrl() .. name end

--- Beta on or off: the next check picks the channel (see check).
function Release:setBeta(on)
    self.state.beta = on and true or false
    self:save()
    self:check(false)
end

-- ------------------------------------------------------------------ fetching

-- Fetch a JSON file into a scratch path, decode it, delete the scratch.
-- callback(data | nil). Only text starting with `{` reaches decodeJson: a
-- missing repo answers with an HTML page, and MoonLoader logs CJSON's parse
-- failure as an [exception] even inside pcall.
function Release:fetchJson(url, name, callback)
    local path = self:scratch(name)
    M.fetch({{url = url, path = path, replace = true}}, function(started)
        local file = started and io.open(path, 'r')
        local text = file and file:read('*a')
        if file then file:close() end
        os.remove(path)
        local data
        if type(text) == 'string' and text:match('^%s*{') and type(decodeJson) == 'function' then
            local ok, decoded = pcall(decodeJson, text)
            if ok and type(decoded) == 'table' then data = decoded end
        end
        callback(data)
    end)
end

-- update.json -> the normalized release: version (top level, else the
-- manifest's), lastversion, the publish fields, files, and the CHECKED
-- manifest. nil when it names no version.
function Release:normalize(data)
    if type(data) ~= 'table' then return nil end
    local deps = depsModule()
    local manifest
    if type(data.modules) == 'table' and deps and deps.checkManifest then
        local m = deps.checkManifest(data.modules)
        if m and m.mod == self.mod then manifest = m end
    end
    local version = type(data.version) == 'string' and data.version or (manifest and manifest.version)
    if type(version) ~= 'string' then return nil end
    return {
        version = version,
        lastversion = type(data.lastversion) == 'string' and data.lastversion or nil,
        date = data.date, time = data.time, updatedBy = data.updatedBy,
        timestamp = tonumber(data.timestamp), commitURL = data.commitURL,
        files = type(data.files) == 'table' and data.files or nil,
        modules = data.modules, manifest = manifest,
    }
end

--[[
    readLegacy(path, keys) -> {state key = value} from a config file's RAW text,
    for a `legacy` hook: a key the mod's table no longer has never loads, so
    it is read where cjc wrote it - tagged (["boolean",true],
    ["string","1.4.49"]) or plain. keys: {stateKey = 'fileKey', ...}.
]]
function M.readLegacy(path, keys)
    local f = path and io.open(path, 'r')
    local raw = f and f:read('*a')
    if f then f:close() end
    if type(raw) ~= 'string' then return nil end
    local out = {}
    for stateKey, fileKey in pairs(keys) do
        local key = '"' .. fileKey .. '"%s*:%s*'
        local v = raw:match(key .. '%[%s*"%a+"%s*,%s*"([^"]*)"%s*%]')       -- ["string","x"]
            or raw:match(key .. '%[%s*"%a+"%s*,%s*([%w%.%-]+)%s*%]')         -- ["boolean",true]
            or raw:match(key .. '"([^"]*)"') or raw:match(key .. '([%w%.%-]+)')
        if v == 'true' then out[stateKey] = true
        elseif v == 'false' then out[stateKey] = false
        elseif v ~= nil then out[stateKey] = v end
    end
    return out
end

-- ------------------------------------------------------------------ the check

function Release:applyStatus(content)
    local mine = self.version
    local newer = cmpVersions(content.version, mine)
    local status
    if newer == -1 then
        status = 'ahead'
    elseif newer == 0 then
        status = 'up_to_date'
    elseif content.lastversion and cmpVersions(content.lastversion, mine) == 1 then
        -- the release says this build is below what still works
        status = (self.state.beta and self:branch() == 'beta') and 'beta_version' or 'outdated'
    else
        status = 'new_version'
    end
    self.status, self.content = status, content
    self.planCache = {}
end

--[[
    Which channels advertise the installed version, from the last check. It is
    what separates "a beta build with Beta switched off" (beta publishes it)
    from "a development build" (nobody does) - and a development build should
    not be asked for a manifest it can never have, so it records itself in the
    sync state, which is the same guard deps.sync reads.
]]
function Release:releaseKind()
    local main, beta = self.channelVersions.main, self.channelVersions.beta
    local mine = self.version
    if not (main or beta) then return 'unknown' end
    if main and cmpVersions(main, mine) == 0 then return 'release' end
    if beta and cmpVersions(beta, mine) == 0 then return 'beta_build' end
    if beta and cmpVersions(mine, beta) == 1 then return 'development' end
    if not beta and main and cmpVersions(mine, main) == 1 then return 'development' end
    return 'release'
end

function Release:markChannels()
    local deps = depsModule()
    if not (deps and deps.readSyncState and deps.writeSyncState) then return end
    local wd = getWorkingDirectory()
    local ok, state = pcall(deps.readSyncState, wd)
    if not ok or type(state) ~= 'table' then return end
    local key = 'manifest:' .. self.mod
    local want = (self:releaseKind() == 'development') and self.version or nil
    if state[key] ~= want then
        state[key] = want
        pcall(deps.writeSyncState, state, wd)
    end
end

-- A repo with no update.json: the version file still answers, entry-only.
function Release:checkVersionFile(done)
    local path = self:scratch('version.txt')
    M.fetch({{url = self:url(self.entry:gsub('%.lua$', '') .. '.txt'), path = path, replace = true}}, function(started)
        local file = started and io.open(path, 'r')
        local text = file and file:read('*a')
        if file then file:close() end
        os.remove(path)
        local remote = text and text:match(VERSION_PATTERN)
        done(remote and {version = remote} or nil)
    end)
end

--[[
    check(announce, callback)

    The channel choice is made HERE, from every channel's update.json: beta is
    used only when the player opted in (state.beta) AND beta advertises the
    same or newer than main - so a beta player comes back to main once main
    catches up, and a stale branch can never strand anyone. A transient fetch
    failure keeps the current channel. A branch that is neither main nor beta
    (alpha, dev) is a power user's: its own update.json only, never switched.

    `announce`: also report "up to date" and a failure, which a typed check
    wants and the silent startup one does not.
]]
--- A check in flight. One whose downloads never reported back (a dropped
--- connection) stops counting after CHECK_STALE seconds, so it can be retried.
local CHECK_STALE = 30
function Release:busy()
    return self.status == 'checking' and os.clock() - (self.checkStarted or 0) < CHECK_STALE
end

function Release:check(announce, callback)
    if self:busy() then return end
    self.status, self.checkStarted = 'checking', os.clock()
    self.planCache = {}
    local current = self:branch()
    local fetchList = {}
    if #self.channels > 1 and (current == 'main' or current == 'beta') then
        for _, c in ipairs(self.channels) do fetchList[#fetchList + 1] = c end
    else
        fetchList[1] = current
    end

    local found, pending = {}, #fetchList
    local function finish()
        self.channelVersions = {}
        for c, content in pairs(found) do self.channelVersions[c] = content.version end
        local target
        local main, beta = found.main, found.beta
        if main and beta then
            target = (self.state.beta and cmpVersions(beta.version, main.version) >= 0) and 'beta' or 'main'
        elseif found[current] then
            target = current
        else
            target = next(found)
        end
        local content = target and found[target]
        if not content then
            -- no update.json: the version file still answers (entry-only)
            return self:checkVersionFile(function(plain)
                if plain then self:answer(plain, announce) else self:failed(announce) end
                if callback then callback(self.status) end
            end)
        end
        if target ~= current then
            self:setBranch(target)
            self.say(target == 'beta' and 'Update channel switched to beta.'
                or 'Update channel switched to main (main is ahead of beta, or Beta is off).')
        end
        self:answer(content, announce)
        self:markChannels()
        if callback then callback(self.status) end
    end
    for _, c in ipairs(fetchList) do
        self:fetchJson(self:branchUrl(c) .. 'update.json', 'update.' .. c .. '.json.tmp', function(data)
            found[c] = self:normalize(data)
            pending = pending - 1
            if pending == 0 then finish() end
        end)
    end
end

function Release:failed(announce)
    self.status, self.content = 'failed', nil
    if announce then self.say('Could not reach the update server.') end
    if self.installWhenFound then self.installWhenFound = false end
end

function Release:answer(content, announce)
    self:applyStatus(content)
    local status = self.status
    local typed = self.installWhenFound
    self.installWhenFound = false
    if status == 'new_version' or status == 'beta_version' or status == 'outdated' then
        if typed then return self:install(false) end
        self.offered = content.version
        self.say(('Version %s is available. Open the menu to install it, or type %s.')
            :format(content.version, self.o.command and (self.o.command .. ' update') or 'the update command'))
        self.toast(('%s %s is available.'):format(self.label, content.version), 'info')
    elseif announce then
        if status == 'ahead' then
            self.say(('Installed %s is newer than %s %s.'):format(self.version, self:branch(), content.version))
        else
            self.say(('Up to date (%s).'):format(self.version))
        end
    end
end

--- A release found by the last check, with a version and (for a manifest
--- that carries one) a publish date.
function Release:hasRelease()
    return self.content ~= nil and self.status ~= 'checking' and self.status ~= 'failed'
end

--- The version offered and not dismissed, or nil.
function Release:offer() return self.offered end
function Release:dismiss() self.offered = nil end

-- ------------------------------------------------------------------ the plan

--[[
    plan(force) -> {kind = 'none' | 'manifest' | 'legacy' | 'entry', plan, files, downgrade}

    What an update (force: a reinstall) of the release in hand would do, for
    the window to SHOW before anything runs; installRelease makes its own
    fresh plan. Cached per release and flag until the next check.
]]
function Release:plan(force)
    local downgrade = self.status == 'ahead'
    local key = (force and 'force' or 'update') .. (downgrade and ':back' or '')
    local cached = self.planCache[key]
    if cached then return cached end
    local report = {kind = 'none', downgrade = downgrade}
    local content = self.hasRelease and self:hasRelease() and self.content
    local deps = depsModule()
    if content then
        if content.manifest and deps and deps.planRelease then
            report.kind = 'manifest'
            report.plan = deps.planRelease({manifest = content.modules, mod = self.mod,
                force = force, downgrade = downgrade})
        elseif content.files then
            report.kind, report.files = 'legacy', content.files
        else
            report.kind = 'entry'
        end
    end
    self.planCache[key] = report
    return report
end

-- ------------------------------------------------------------------ install

function Release:beforeInstall()
    self.state.updateInProgress = true
    self.state.lastVersion = self.version
    self:save()
    if self.cfg then pcall(self.cfg.flush, self.cfg) end
    if self.o.beforeInstall then pcall(self.o.beforeInstall) end
end

function Release:installFailed()
    self.state.updateInProgress = false
    self:save()
end

--[[
    install(force)

    With a manifest: deps.installRelease - plans against every OTHER installed
    mod, refuses on a conflict (naming it), stages every file, the entry last.
    force = REINSTALL (this mod's own files fetched again); in the `ahead`
    state it is a DOWNGRADE, this mod's own files pinned to that release.
    A release with `files` and no manifest (autobind before b57): every listed
    lib file and the entry staged, validated as a set, the entry last. A repo
    with only a version file: the entry alone (new()'s path).
]]
function Release:install(force)
    local content = self.content
    if not content then
        self.say('No release information yet - check for updates first.')
        return
    end
    self.offered = nil
    local deps = depsModule()
    if content.manifest and deps and deps.installRelease then
        self.say((force and 'Reinstalling %s %s...' or 'Downloading %s %s and the libraries it needs...')
            :format(self.label, content.version))
        deps.installRelease({
            manifest = content.modules, mod = self.mod, scriptPath = self.o.scriptPath,
            force = force, downgrade = self.status == 'ahead',
            log = self.log and self.log.info and function(msg) self.log.info('update: %s', tostring(msg)) end or nil,
            beforeInstall = function() self:beforeInstall() end,
        }, function(ok, message, count)
            if not ok then
                self:installFailed()
                self.say(('Update failed - nothing was changed: %s'):format(tostring(message)))
                return
            end
            self.say(('Update installed (%d file(s)).'):format(count or 0))
            self.o.reload()
        end)
        return
    end
    if content.files then return self:installLegacy(content) end
    self.updater.pending = content.version
    self.updater:install()
end

function Release:installLegacy(content)
    local deps = depsModule()
    if not (deps and deps.validate and deps.installFile) then
        self.say('Update failed: akacross.deps is too old to install this release.')
        return
    end
    local wd = getWorkingDirectory()
    local list = {}
    for _, rel in ipairs(content.files) do
        -- remote input: plain lib-relative paths only
        if type(rel) == 'string' and not rel:find('%.%.') and not rel:find('^[\\/]') then
            local target = wd .. '\\lib\\' .. rel:gsub('/', '\\')
            list[#list + 1] = {url = self:url('lib/' .. rel), path = target .. '.new', replace = true, target = target}
        end
    end
    -- the entry last: its swap is the commit point of the whole update
    list[#list + 1] = {url = self:url(self.entry), path = self.o.scriptPath .. '.new', replace = true,
                       target = self.o.scriptPath, entry = true}
    local function discard() for _, f in ipairs(list) do os.remove(f.path) end end
    self.say(('Downloading %s %s (%d files)...'):format(self.label, content.version, #list))
    M.fetch(list, function(started)
        if not started then discard(); self:installFailed(); self.say('Update download failed.'); return end
        for _, f in ipairs(list) do
            local ok, why = deps.validate(f.path)
            if ok and f.entry then
                local h = io.open(f.path, 'r')
                local text = h and h:read('*a')
                if h then h:close() end
                if not (text and text:find(content.version, 1, true)) then ok, why = false, 'version mismatch' end
            end
            if not ok then
                discard(); self:installFailed()
                self.say(('Update failed validation (%s) - nothing was changed.'):format(tostring(why)))
                return
            end
        end
        self:beforeInstall()
        for _, f in ipairs(list) do
            if not deps.installFile(f.path, f.target) then
                discard(); self:installFailed()
                self.say('Update could not be installed completely - run it again.')
                return
            end
        end
        self.say('Update installed.')
        self.o.reload()
    end)
end

-- ------------------------------------------------------------------ integrity

--[[
    INTEGRITY: is the code running the code that was published?

    The predicate is the LOCAL manifest (lib/<mod>/manifest.lua), which ships
    with a release and names the version it was made for: a match means "this
    is a published build, and here is what it should contain". A working copy
    has none for its version and is `unverified` - the honest answer, not a
    warning. A shared lib/akacross file at a DIFFERENT version is not modified
    (another mod may have installed a newer one); only exactly the version the
    manifest names, with different bytes, counts. Once per session; file hashes
    are cached against size and mtime by akacross.deps.
    -> {state = 'unverified' | 'clean' | 'modified', own = {paths}, runtime = {paths}, reason}
]]
function Release:integrity()
    if self.integrityResult then return self.integrityResult end
    local function compute()
        local deps = depsModule()
        if not (deps and deps.loadManifest and deps.fileHash and deps.fileMeta) then
            return {state = 'unverified', own = {}, runtime = {}, reason = 'akacross.deps is too old to verify'}
        end
        local wd = getWorkingDirectory()
        local manifest = deps.loadManifest(wd .. '\\lib\\' .. self.mod .. '\\manifest.lua')
        if not manifest or manifest.version ~= self.version then
            return {state = 'unverified', own = {}, runtime = {}, reason = 'no manifest for this version'}
        end
        local result = {state = 'clean', own = {}, runtime = {}, version = manifest.version}
        if manifest.entrySha256 then
            local actual = deps.fileHash(self.o.scriptPath, wd)
            if actual and actual ~= manifest.entrySha256 then result.own[#result.own + 1] = self.entry end
        end
        for path, spec in pairs(manifest.files or {}) do
            if spec.sha256 then
                local file = wd .. '\\lib\\' .. path:gsub('/', '\\')
                local meta = deps.fileMeta(file)
                if meta and (not spec.version or meta.version == spec.version) then
                    local actual = deps.fileHash(file, wd)
                    if actual and actual ~= spec.sha256 then
                        local bucket = path:match('^akacross/') and result.runtime or result.own
                        bucket[#bucket + 1] = 'lib/' .. path
                    end
                end
            end
        end
        if deps.flushHashCache then pcall(deps.flushHashCache) end
        table.sort(result.own); table.sort(result.runtime)
        if #result.own > 0 or #result.runtime > 0 then result.state = 'modified' end
        return result
    end
    local ok, result = pcall(compute)
    self.integrityResult = (ok and type(result) == 'table') and result
        or {state = 'unverified', own = {}, runtime = {}, reason = 'the check failed'}
    return self.integrityResult
end

--- One line for a UI or a log.
function Release:integritySummary()
    local r = self:integrity()
    if r.state == 'unverified' then return 'not verified (' .. (r.reason or 'working copy') .. ')' end
    if r.state == 'clean' then return 'verified against the release' end
    local parts = {}
    if #r.own > 0 then parts[#parts + 1] = ('%d of %s\'s own'):format(#r.own, self.mod) end
    if #r.runtime > 0 then parts[#parts + 1] = ('%d shared akacross'):format(#r.runtime) end
    return 'edited locally: ' .. table.concat(parts, ', ')
end

-- ------------------------------------------------------------------ changelog

local function sortedEntries(self, list)
    table.sort(list, function(a, b) return cmpVersions(a.version, b.version) > 0 end)
    for _, e in ipairs(list) do e.cmp = cmpVersions(e.version, self.version) end
    return list
end

-- The entry's own changeLog table ({['1.2'] = {'line', ...}}), as entries.
function Release:localChangelog()
    local t = self.o.changeLog
    if type(t) ~= 'table' then return nil end
    local list = {}
    for version, lines in pairs(t) do
        if type(lines) == 'table' then
            local changes = {}
            for _, line in ipairs(lines) do changes[#changes + 1] = tostring(line) end
            list[#list + 1] = {version = tostring(version), changes = changes}
        end
    end
    return #list > 0 and sortedEntries(self, list) or nil
end

--[[
    changelog(force) -> the state {status = idle|loading|ready|failed, branch,
    entries = {{version, date, changes, cmp}}, note}. changelog.json from the
    channel's branch when the repo publishes one; otherwise the entry's own
    changeLog table. An answer that lands after a channel switch is dropped.
]]
function Release:changelog(force, onDone)
    local st, branch = self.changelogState, self:branch()
    if st.status == 'loading' then return st end
    if not force and st.status == 'ready' and st.branch == branch then
        if onDone then onDone(st) end
        return st
    end
    st.status, st.branch = 'loading', branch
    st.note = ('Fetching the changelog from the %s branch...'):format(branch)
    self:fetchJson(self:branchUrl(branch) .. 'changelog.json', 'changelog.json.tmp', function(data)
        if st.branch ~= branch then return end
        local list = {}
        if type(data) == 'table' and type(data.entries) == 'table' then
            for _, e in ipairs(data.entries) do
                local changes = {}
                for _, c in ipairs(e.changes or {}) do changes[#changes + 1] = tostring(c) end
                list[#list + 1] = {version = tostring(e.version or '?'), date = e.date and tostring(e.date) or nil,
                                   changes = changes}
            end
        end
        local entries = #list > 0 and sortedEntries(self, list) or self:localChangelog()
        if not entries then
            st.status, st.entries = 'failed', nil
            st.note = ('No changelog published on the %s branch.'):format(branch)
        else
            st.entries, st.status = entries, 'ready'
            st.note = ('%d release(s), newest first. You are running %s.'):format(#entries, self.version)
        end
        if onDone then onDone(st) end
    end)
    return st
end

-- ------------------------------------------------------------------ lifecycle

--[[
    start() - main(), once SA-MP is up. After an update: "updated from X to Y"
    and this version's changes (UPD-3). Otherwise the startup check when the
    player turned it on (UPD-2: off by default, offer only).
]]
function Release:start()
    -- First run of config/<mod>/update.json: what the mod kept before 0.3.0
    -- (its own Beta, an update its OLD updater had in flight) comes over once.
    if self.o.legacy and self.cfg and self.cfg.outcome and self.cfg:outcome('update') == 'fresh' then
        local ok, old = pcall(self.o.legacy)
        if ok and type(old) == 'table' then
            for _, k in ipairs({'beta', 'updateInProgress', 'lastVersion', 'branch'}) do
                if old[k] ~= nil then self.state[k] = old[k] end
            end
            self:save()
        end
    end
    if self.state.updateInProgress then
        self.state.updateInProgress = false
        self:save()
        self.say(('Updated from %s to %s.'):format(tostring(self.state.lastVersion ~= '' and self.state.lastVersion or '?'),
            self.version))
        -- this version's changes: the in-script changeLog, else the published one
        local function sayChanges(entries)
            for _, e in ipairs(entries or {}) do
                if e.cmp == 0 then
                    for _, line in ipairs(e.changes) do self.say('- ' .. line) end
                    return true
                end
            end
            return false
        end
        if not sayChanges(self:localChangelog()) then
            self:changelog(false, function(st) sayChanges(st.entries) end)
        end
        return
    end
    if self.state.checkForUpdates then self:check(false) end
end

--[[
    sayVersion() - `/<cmd> version` (META-4): "<label> <version>" and this
    version's changes - the entry's changeLog, else the published
    changelog.json - or a line saying there are none.
]]
function Release:sayVersion()
    local channels = self.o.channels
    local channel = (type(channels) == 'table' and #channels > 1) and (' (%s channel)'):format(self:branch()) or ''
    self.say(('%s %s%s'):format(self.o.label or self.o.mod or '?', self.version, channel))
    local function sayChanges(entries)
        for _, e in ipairs(entries or {}) do
            if e.cmp == 0 then
                for _, line in ipairs(e.changes) do self.say('- ' .. line) end
                return true
            end
        end
        return false
    end
    if sayChanges(self:localChangelog()) then return end
    self:changelog(false, function(st)
        if not sayChanges(st.entries) then self.say('No changes recorded for this version.') end
    end)
end

--- `/<cmd> update` -> true when handled. Installs what an earlier check
--- found, else checks and installs if a newer release is there.
function Release:command(params)
    local word = tostring(params or ''):match('^%s*(%S*)')
    word = word and word:lower() or ''
    if word == 'version' then self:sayVersion() return true end
    if word ~= 'update' then return false end
    if self.content and (self.status == 'new_version' or self.status == 'beta_version' or self.status == 'outdated') then
        self:install(false)
    else
        self.installWhenFound = true
        self:check(true)
    end
    return true
end

local STATUS_TEXT = {
    idle = 'Not checked yet', checking = 'Checking...', failed = 'Check failed',
    up_to_date = 'Up to date', new_version = 'Update available', beta_version = 'Beta update available',
    outdated = 'Update required', ahead = 'Ahead of the release',
}
--- 'Update available - 1.2' and the like.
function Release:statusText()
    local text = STATUS_TEXT[self.status] or self.status
    if self.content and (self.status == 'new_version' or self.status == 'beta_version'
            or self.status == 'outdated' or self.status == 'ahead') then
        text = text .. ' - ' .. self.content.version
    elseif self.status == 'up_to_date' then
        text = text .. ' - ' .. self.version
    end
    return text
end

return M
