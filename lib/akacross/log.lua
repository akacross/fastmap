--[[
    akacross.log - leveled logging with a chat sink, a console sink and a
    file sink (logs/akacross.log).

    WHY

    Every mod here printed through one switch: a debug flag that was either off
    (nothing at all, errors included) or on (every message, to chat and the
    console alike). There was no way to see errors without also seeing every
    "Timers initialized", and no way to look at one feature without the rest.

    ONE LEVEL, PLUS AREAS

        off < error < warn < info < debug < trace

    The player picks one level: messages at it or above show in chat.
    `error` is something that failed; `warn` is something off that the script
    worked around; `info` is a notable event a player might want to know about;
    `debug` is what a developer follows a feature by; `trace` is per-tick or
    per-message detail nobody wants on by default.

    The console (print, which MoonLoader writes to moonloader.log) takes the
    same and never less than warn, so errors are always on record whatever the
    player chose for chat.

    THE FILE (0.2.0). moonloader.log is every script's output, starts over
    every game session, and is where warnings used to be the only thing kept.
    A shared logger also writes moonloader/logs/akacross.log: the same lines
    as the console plus info, each with the time, the script and the area, so
    what a mod did can be read back after the game is closed. Every script
    using this module appends to the one file; each line names its script.
    It is opened when the saved levels load, rotated to akacross.old.log at
    that moment when it has grown past ROTATE_AT, and flushed per line (the
    Windows C runtime has no real line buffering, and a crash must not take
    the last lines with it).

    An area is the part of the mod a message comes from ('capture', 'vest').
    Turning one on shows its debug lines without raising the level for
    everything else. Areas only ever make things louder; `off` clears them.

    FORMATTING IS LAZY

        L.debug('turf %d entered', i)

    formats only when some sink will take the line. A disabled level costs one
    comparison, which is what makes it safe to leave debug and trace lines in
    code that runs every frame.

    REPEATS ARE FOLDED

    The same line from the same place within `repeatWindow` seconds is
    swallowed and counted; the next time it gets through it says how many were
    skipped. An error that fires every frame therefore costs one chat line per
    window, not sixty a second.

    BUFFERED UNTIL CONFIGURED

    A mod's saved levels are not known until its config loads, and the most
    useful startup lines come before that. Until `load()` is first called,
    messages are kept (up to BUFFER_MAX) and replayed against the loaded levels.

    ONE LOGGER PER SCRIPT, FOUND BY THE MODULES THEMSELVES

    The entry makes the logger with `shared = true`; a module takes its scope
    with `require('akacross.log').scope('capture')` and never needs a global.
    That scope looks the shared logger up when it is CALLED, not when it is
    made, so load order does not matter, and a module loaded on its own (a
    test, a script that never made one) logs through a plain console logger
    instead of failing to load.

    PURE LUA. No natives: the sinks are injected, so tests drive it with fakes.
]]

local M = { _VERSION = '0.2.1' }

-- ---------------------------------------------------------------------------
-- Levels
-- ---------------------------------------------------------------------------
M.OFF = 0
M.ERROR = 1
M.WARN = 2
M.INFO = 3
M.DEBUG = 4
M.TRACE = 5
M.NAMES = {[0] = 'off', 'error', 'warn', 'info', 'debug', 'trace'}

-- chat colours, one per level
M.COLORS = {
    [1] = 0xE05555, -- error
    [2] = 0xE0A040, -- warn
    [3] = 0xFFFFFF, -- info
    [4] = 0x8FD18F, -- debug
    [5] = 0x9A9A9A, -- trace
}

local ALIASES = {
    off = 0, none = 0, ['0'] = 0,
    error = 1, err = 1, ['1'] = 1,
    warn = 2, warning = 2, ['2'] = 2,
    info = 3, ['3'] = 3,
    debug = 4, ['4'] = 4,
    trace = 5, all = 5, ['5'] = 5,
}

--- A level from a name or a number; nil when it is neither.
function M.level(v)
    if type(v) == 'number' then
        v = math.floor(v)
        if v >= 0 and v <= 5 then return v end
        return nil
    end
    if type(v) ~= 'string' then return nil end
    return ALIASES[v:lower()]
end

function M.name(level) return M.NAMES[level] or tostring(level) end

-- ---------------------------------------------------------------------------
-- Areas, as the one-line string a config stores them in
-- ---------------------------------------------------------------------------
--- {capture = 4, vest = 5} -> "capture=debug,vest=trace", sorted so the
--- saved value does not churn with hash order.
function M.encodeAreas(t)
    local keys = {}
    for k in pairs(t or {}) do keys[#keys + 1] = k end
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do parts[#parts + 1] = k .. '=' .. M.name(t[k]) end
    return table.concat(parts, ',')
end

--- The inverse. Entries that do not parse are dropped, not fatal: a hand-
--- edited config must not stop a mod logging.
function M.decodeAreas(s)
    local t = {}
    if type(s) ~= 'string' then return t end
    for name, lvl in s:gmatch('([%w_%.%-]+)%s*=%s*([%w]+)') do
        local level = M.level(lvl)
        if level then t[name:lower()] = level end
    end
    return t
end

--[[
    guess(text) -> level, for a line that arrives already written: a library's
    `log = function(msg)` hook, which has one string and no level. Errors and
    warnings must not drop to info, or they would leave moonloader.log; words
    are all there is to go on.
]]
local ERROR_WORDS = {'error', 'failed', 'fail:', 'cannot', 'could not', 'unreadable', 'crash',
                     'attempt to', 'stack traceback'}
local WARN_WORDS = {'warn', 'missing', 'unavailable', 'not available', 'invalid', 'unknown',
                    'skipp', 'refus', 'stale', 'unverified', 'timed out', 'retry',
                    'not supported', 'did not', 'note:', 'disabled'}
function M.guess(text)
    local t = tostring(text):lower()
    for _, w in ipairs(ERROR_WORDS) do if t:find(w, 1, true) then return M.ERROR end end
    for _, w in ipairs(WARN_WORDS) do if t:find(w, 1, true) then return M.WARN end end
    return M.INFO
end

local function stripTags(s)
    if not s:find('{', 1, true) then return s end
    return (s:gsub('{%x%x%x%x%x%x}', ''))
end

-- ---------------------------------------------------------------------------
-- Logger
-- ---------------------------------------------------------------------------
local BUFFER_MAX = 200
local REPEAT_KEYS_MAX = 256
local ROTATE_AT = 1024 * 1024
M.FILE_NAME = 'akacross.log'

--[[
    MoonLoader's natives, looked up as ordinary globals and not with
    rawget(_G, ...): a host that hands scripts their API through the chunk's
    environment (moondev does) has them there and not in _G, and a plain read
    of an absent one is just nil.
]]
local function native(name)
    if name == 'getWorkingDirectory' then return getWorkingDirectory end
    if name == 'thisScript' then return thisScript end
    if name == 'createDirectory' then return createDirectory end
end

--- Where the shared file goes in MoonLoader, or nil outside it.
function M.defaultFilePath()
    local wd = native('getWorkingDirectory')
    if type(wd) ~= 'function' then return nil end
    local ok, dir = pcall(wd)
    if not ok or type(dir) ~= 'string' then return nil end
    return dir .. '\\logs\\' .. M.FILE_NAME
end

-- Session headers already written by this Lua state, by path: the fallback
-- logger and the shared one can both open the file in one script.
local headed = {}

local function scriptName()
    local ts = native('thisScript')
    if type(ts) ~= 'function' then return nil end
    local ok, scr = pcall(ts)
    return ok and type(scr) == 'table' and scr.name or nil
end

--[[
    new{...}

      chat(text, level)   the chat sink; nil means no chat
      console(text)       the console sink; defaults to print
      level               default M.OFF - nothing in chat until asked for
      consoleFloor        default M.WARN - the console always takes this much
      onChange(logger)    called after set/setArea/toggle/off/command, so the
                          mod can save state()
      now()               clock for repeat folding; defaults to os.clock
      repeatWindow        seconds; default 5, 0 disables folding
      buffer              default true - hold messages until load()
      shared              make this THE logger of the script, the one
                          M.scope() and M.get() hand out
      file                path of the log file; true for logs/akacross.log,
                          false for none. Default: on for a shared logger
                          inside MoonLoader, off otherwise
      fileFloor           default M.INFO - the file always takes this much
      name                script name on each file line; default thisScript()
      openFile(path, mode) defaults to io.open; the tests inject one
]]
local pendingAreas = {}   -- scopes made through M.scope before any logger

function M.new(opts)
    opts = opts or {}
    local self = {
        level = M.level(opts.level) or M.OFF,
        areas = {},          -- area name -> level it is raised to
        known = {},          -- name -> true, every scope ever made
    }
    local floor = M.level(opts.consoleFloor) or M.WARN

    -- A local, not a field: every function field is wrapped for colon calls
    -- below, and the wrapper would drop the logger this is called with.
    local onChange = opts.onChange
    local chatSink = opts.chat
    -- print looked up when used, not when made: a test (or anything else)
    -- that replaces print later is still who hears it
    local consoleSink = opts.console or function(s) print(s) end
    local now = opts.now or os.clock
    local window = opts.repeatWindow or 5
    local buffered = (opts.buffer ~= false) and {} or nil
    local repeats, repeatCount = {}, 0

    local filePath = opts.file
    if filePath == true or (filePath == nil and opts.shared) then filePath = M.defaultFilePath() end
    if type(filePath) ~= 'string' then filePath = nil end
    local fileFloor = M.level(opts.fileFloor) or M.INFO
    local openFile = opts.openFile or io.open
    local fileName = opts.name
    local fileHandle          -- opened on the first line
    self.filePath = filePath

    -- Open, rotating first when the file has grown too big. Any failure turns
    -- the file off for this logger and says so once on the console, rather
    -- than trying again on every line.
    local function openLog()
        if fileHandle then return fileHandle end
        if not filePath then return nil end
        local dir = filePath:match('^(.*)[/\\]')
        local mk = native('createDirectory')
        if dir and type(mk) == 'function' then pcall(mk, dir) end
        local existing = openFile(filePath, 'rb')
        if existing then
            local size = existing:seek('end') or 0
            existing:close()
            if size > ROTATE_AT then
                local old = filePath:gsub('%.log$', '') .. '.old.log'
                os.remove(old)
                -- another script may hold it open; then it just keeps growing
                os.rename(filePath, old)
            end
        end
        local f, err = openFile(filePath, 'ab')
        if not f then
            filePath, self.filePath = nil, nil
            pcall(consoleSink, '[WARN] log: cannot write ' .. tostring(M.FILE_NAME) .. ': ' .. tostring(err))
            return nil
        end
        fileHandle = f
        fileName = fileName or scriptName() or '?'
        if not headed[filePath] then
            headed[filePath] = true
            f:write(('---- %s  %s started ----\r\n'):format(os.date('%Y-%m-%d %H:%M:%S'), fileName))
            f:flush()
        end
        return f
    end

    local function fileWrite(line)
        local f = openLog()
        if not f then return end
        local ok = pcall(function()
            f:write(os.date('%Y-%m-%d %H:%M:%S'), '  ', fileName, '  ', line, '\r\n')
            f:flush()
        end)
        if not ok then fileHandle = nil end
    end

    -- Every function here works called either way, log.warn(...) or
    -- log:warn(...): a colon call hands the table in first, and is dropped.
    local function method(t, fn)
        return function(a, ...)
            if a == t then return fn(...) end
            return fn(a, ...)
        end
    end

    -- What each sink takes for one area: chat takes the level (an area can
    -- only raise it), the console takes the same and never less than its
    -- floor, and the file the same as the console and never less than its own.
    local function levels(cat)
        local chat = self.level
        local raised = cat and self.areas[cat]
        if raised and raised > chat then chat = raised end
        local console = chat > floor and chat or floor
        local file = 0
        if filePath then file = console > fileFloor and console or fileFloor end
        if not chatSink then chat = 0 end
        return chat, console, file
    end

    -- Would a message at `level` in `cat` reach any sink right now?
    local function isEnabled(level, cat)
        if buffered then return true end
        local chat, console, file = levels(cat)
        return level <= chat or level <= console or level <= file
    end

    local function format(fmt, ...)
        if select('#', ...) == 0 then return tostring(fmt) end
        local ok, s = pcall(string.format, fmt, ...)
        if ok then return s end
        -- a bad format string must not lose the message
        local parts = {tostring(fmt)}
        for i = 1, select('#', ...) do parts[#parts + 1] = tostring((select(i, ...))) end
        return table.concat(parts, ' ')
    end

    -- Folded repeats: returns false to swallow, or the text to emit (with the
    -- skipped count appended when there was one).
    local function fold(level, cat, text)
        if window <= 0 then return text end
        local key = level .. '\0' .. (cat or '') .. '\0' .. text
        local t = now()
        local r = repeats[key]
        if r and t - r.at < window then
            r.skipped = r.skipped + 1
            return false
        end
        local skipped = r and r.skipped or 0
        if not r then
            if repeatCount >= REPEAT_KEYS_MAX then repeats, repeatCount = {}, 0 end
            repeatCount = repeatCount + 1
            r = {}
            repeats[key] = r
        end
        r.at, r.skipped = t, 0
        if skipped > 0 then
            return ('%s (repeated %d more time%s)'):format(text, skipped, skipped == 1 and '' or 's')
        end
        return text
    end

    local function emit(level, cat, text)
        local chat, console, file = levels(cat)
        if level > chat and level > console and level > file then return end
        text = fold(level, cat, text)
        if not text then return end
        local head = cat and (cat .. ': ') or ''
        if level <= console then
            pcall(consoleSink, ('[%s] %s%s'):format(M.NAMES[level]:upper(), head, stripTags(text)))
        end
        if level <= file then
            fileWrite(('%-5s %s%s'):format(M.NAMES[level]:upper(), head, stripTags(text)))
        end
        if level <= chat then
            pcall(chatSink, ('{%06x}%s{FFFFFF} %s%s'):format(M.COLORS[level], M.NAMES[level], head, text), level)
        end
    end

    local function write(level, cat, fmt, ...)
        if buffered then
            if #buffered < BUFFER_MAX then
                buffered[#buffered + 1] = {level, cat, format(fmt, ...)}
            end
            return
        end
        local chat, console, file = levels(cat)
        if level > chat and level > console and level > file then return end
        emit(level, cat, format(fmt, ...))
    end

    --- A logger for one part of the mod. Methods are plain functions
    --- (L.warn(...), not L:warn(...)), so they can be passed as callbacks.
    function self.scope(cat)
        if cat then
            cat = tostring(cat):lower()
            self.known[cat] = true
        end
        local L = {category = cat}
        for level = 1, 5 do
            L[M.NAMES[level]] = function(fmt, ...) return write(level, cat, fmt, ...) end
        end
        --- L.log(level, fmt, ...) for a level chosen at run time
        function L.log(level, fmt, ...)
            level = M.level(level)
            if level and level > 0 then return write(level, cat, fmt, ...) end
        end
        --- L.line(text): one finished line, level guessed from its words and
        --- a leading "[TAG] " or "akacross.<lib>: " dropped. For `log = print`
        --- style hooks.
        function L.line(text)
            text = tostring(text):gsub('^%[[%w_%-%. ]+%]%s*', '')
            -- a library that names itself ("akacross.claims: ..."): the area says it
            text = text:gsub('^akacross%.[%w_]+:%s*', '')
            return write(M.guess(text), cat, '%s', text)
        end
        --- Would L.<level>(...) print anything right now? For guarding work
        --- that only exists to build a message.
        function L.enabled(level) return isEnabled(M.level(level) or 0, cat) end
        for k, v in pairs(L) do
            if type(v) == 'function' then L[k] = method(L, v) end
        end
        return L
    end

    -- The root scope's functions live on the logger itself.
    local root = self.scope(nil)
    for k, v in pairs(root) do if k ~= 'category' then self[k] = v end end

    -- A failing save is reported, not swallowed: the player just changed a
    -- level and would otherwise find it gone after the next restart.
    local function changed()
        if not onChange then return end
        local ok, err = pcall(onChange, self)
        if not ok then pcall(consoleSink, '[ERROR] log: saving the level failed: ' .. tostring(err)) end
    end

    --[[
        load{level =, areas =} - apply saved state without firing onChange.
        The first call flushes what was buffered, judged against this state
        rather than the defaults.
    ]]
    function self.load(state)
        state = state or {}
        self.level = M.level(state.level) or self.level
        if state.areas ~= nil then
            self.areas = type(state.areas) == 'string' and M.decodeAreas(state.areas) or state.areas
        end
        if buffered then
            local pending = buffered
            buffered = nil
            -- the session header goes in even when nothing else does, so the
            -- file shows every start and the next line has a context
            openLog()
            for _, m in ipairs(pending) do
                if m[4] then
                    if filePath then
                        fileWrite(('%-5s %s%s'):format(M.NAMES[m[1]]:upper(), m[2] and (m[2] .. ': ') or '', stripTags(m[3])))
                    end
                else
                    emit(m[1], m[2], m[3])
                end
            end
        end
        return self
    end

    --- set(level) -> true, or false and why
    function self.set(level)
        local lv = M.level(level)
        if not lv then return false, ('unknown level %q'):format(tostring(level)) end
        self.level = lv
        changed()
        return true
    end

    --- setArea(name, level) - raise one area; nil puts it back
    function self.setArea(area, level)
        area = tostring(area):lower()
        if level == nil then
            self.areas[area] = nil
        else
            local lv = M.level(level)
            if not lv then return false, ('unknown level %q'):format(tostring(level)) end
            self.areas[area] = lv > 0 and lv or nil
        end
        changed()
        return true
    end

    --- toggle(name) -> true when the area is now showing debug, false when off
    function self.toggle(area)
        area = tostring(area):lower()
        local on = not self.areas[area]
        self.setArea(area, on and M.DEBUG or nil)
        return on
    end

    --- Everything off: the level, and every area.
    function self.off()
        self.level, self.areas = M.OFF, {}
        changed()
    end

    --- {level =, areas = "capture=debug,..."} - the saveable state
    function self.state()
        return {level = self.level, areas = M.encodeAreas(self.areas)}
    end

    --[[
        record(level, area, fmt, ...) - the file only, never chat or the
        console. For a line that belongs on record but whose caller already
        told the player (an error handler whose call site logs its own
        failure), so it is not shown twice.
    ]]
    function self.record(level, cat, fmt, ...)
        level = M.level(level)
        if not level or level == 0 or not filePath then return end
        cat = cat and tostring(cat):lower() or nil
        local text = format(fmt, ...)
        if buffered then
            if #buffered < BUFFER_MAX then buffered[#buffered + 1] = {level, cat, text, true} end
            return
        end
        local head = cat and (cat .. ': ') or ''
        fileWrite(('%-5s %s%s'):format(M.NAMES[level]:upper(), head, stripTags(text)))
    end

    --- Close the file; the next line written opens it again.
    function self.close()
        if fileHandle then pcall(fileHandle.close, fileHandle); fileHandle = nil end
    end

    --- Sorted list of every area a scope was made for.
    function self.knownAreas()
        local list = {}
        for k in pairs(self.known) do list[#list + 1] = k end
        table.sort(list)
        return list
    end

    --[[
        command(args, usage) -> lines

        The whole command, for any mod to mount under its own name. `usage`
        is how the command is typed (e.g. "/ab log"). Returns lines to show.

            (nothing)      what is showing, and how to change it
            <level>        show that level and above in chat
            off            nothing in chat, every area off
            <area>         toggle one area's debug lines
            <area> <level> raise one area to a chosen level (or `off`)
    ]]
    --[[
        reply(args, usage, send) - run command() and show its lines: the one
        call a mod's `log` subcommand needs. `send(line)` defaults to chat
        with the script's name, or the console before SA-MP is up.
    ]]
    function self.reply(args, usage, send)
        send = send or function(line)
            local chat = rawget(_G, 'sampAddChatMessage') or sampAddChatMessage
            local up = rawget(_G, 'isSampAvailable') or isSampAvailable
            if type(chat) == 'function' and type(up) == 'function' and up() then
                chat(('{9A9A9A}[%s]{FFFFFF} %s'):format(fileName or scriptName() or 'log', line), -1)
            else
                print(line)
            end
        end
        for _, line in ipairs(self.command(args, usage)) do pcall(send, line) end
    end

    function self.command(args, usage)
        usage = usage or 'log'
        local a, b = tostring(args or ''):lower():match('^%s*(%S*)%s*(%S*)')
        local out = {}
        local function add(s) out[#out + 1] = s end
        local levelsList = 'off, error, warn, info, debug, trace'
        local function areasLine()
            local known = self.knownAreas()
            if #known > 0 then add('Areas: ' .. table.concat(known, ', ')) end
        end

        if a == '' then
            if self.level == M.OFF then
                add('Nothing in chat. Errors and warnings still go to moonloader.log.')
            else
                add(('Showing %s and above in chat.'):format(M.name(self.level)))
            end
            if filePath then
                local _, _, fileLevel = levels(nil)
                add(('Also written to logs\\%s (%s and above).'):format(M.FILE_NAME, M.name(fileLevel)))
            end
            local on = {}
            for _, area in ipairs(self.knownAreas()) do
                if self.areas[area] then on[#on + 1] = area end
            end
            for area in pairs(self.areas) do
                if not self.known[area] then on[#on + 1] = area end
            end
            if #on > 0 then add('Also showing everything from: ' .. table.concat(on, ', ')) end
            add(('%s <%s>  |  %s <area> to toggle one'):format(usage, levelsList:gsub(', ', '|'), usage))
            areasLine()
            return out
        end

        if a == 'off' and b == '' then
            self.off()
            add('Logging off. Errors and warnings still go to moonloader.log.')
            return out
        end

        if M.level(a) and b == '' then
            self.set(a)
            add(('Showing %s and above in chat.'):format(M.name(self.level)))
            return out
        end

        if self.known[a] or self.areas[a] then
            if b == '' then
                local on = self.toggle(a)
                add(on and ('%s: on'):format(a) or ('%s: off'):format(a))
            else
                local ok, err = self.setArea(a, b)
                if ok then
                    add(self.areas[a] and ('%s: %s and above'):format(a, M.name(self.areas[a])) or ('%s: off'):format(a))
                else
                    add(err .. ' - use ' .. levelsList)
                end
            end
            return out
        end

        add(('Unknown "%s". Levels: %s.'):format(a, levelsList))
        areasLine()
        return out
    end

    for k, v in pairs(self) do
        if type(v) == 'function' then self[k] = method(self, v) end
    end
    if opts.shared then
        M.shared = self
        for cat in pairs(pendingAreas) do self.known[cat] = true end
    end
    return self
end

-- ---------------------------------------------------------------------------
-- The script's shared logger, and scopes that find it on their own
-- ---------------------------------------------------------------------------
local fallback

--[[
    setup{name =, chat =, level =, ...} -> the script's shared logger, made
    the first time and handed back after that.

    For a mod with no saved logging settings (every one but autobind, today):
    unlike new{shared = true} there is no startup buffer, because there is no
    config load to wait for - lines go out as they are written. Any option of
    new() can be passed; `shared` is implied.
]]
--[[
    SAVED LEVELS FOR MODS WITHOUT A CONFIG FOR THEM.

    What `/<mod> log` sets has to survive a restart, and none of the mods
    other than autobind has a config field for it. So setup() keeps them in
    one small file, config\akacross\log.txt, a line per script:

        <script>\t<level>\t<areas>

    Read when the logger is made, rewritten (this script's line only) when the
    player changes something. Several scripts share the file, so a write
    re-reads it first rather than writing back what it read at startup.
]]
M.STATE_FILE = 'log.txt'

function M.statePath()
    local wd = native('getWorkingDirectory')
    if type(wd) ~= 'function' then return nil end
    local ok, dir = pcall(wd)
    if not ok or type(dir) ~= 'string' then return nil end
    return dir .. '\\config\\akacross\\' .. M.STATE_FILE
end

local function readStates(path, open)
    local states, order = {}, {}
    local f = path and open(path, 'rb')
    if not f then return states, order end
    for line in (f:read('*a') or ''):gmatch('[^\r\n]+') do
        local name, level, areas = line:match('^([^\t]+)\t([^\t]*)\t?(.*)$')
        if name then
            if not states[name] then order[#order + 1] = name end
            states[name] = {level = level, areas = areas}
        end
    end
    f:close()
    return states, order
end

local function writeState(path, open, name, state)
    local states, order = readStates(path, open)
    if not states[name] then order[#order + 1] = name end
    states[name] = {level = M.name(state.level), areas = state.areas or ''}
    local dir = path:match('^(.*)[/\\]')
    local mk = native('createDirectory')
    if dir and type(mk) == 'function' then pcall(mk, dir) end
    local f, err = open(path, 'wb')
    if not f then return false, err end
    for _, n in ipairs(order) do
        f:write(('%s\t%s\t%s\r\n'):format(n, states[n].level, states[n].areas))
    end
    f:close()
    return true
end

--[[
    setup{name =, chat =, level =, ...} -> the script's shared logger, made
    the first time and handed back after that.

    For a mod with no saved logging settings of its own (every one but
    autobind): no startup buffer, because there is no config load to wait
    for; chat defaults to SA-MP's chat under the script's name; and the level
    and areas are loaded from, and saved to, config\akacross\log.txt
    (`state = false` to opt out, or `state = path`). Any option of new() can
    be passed; `shared` is implied.
]]
function M.setup(opts)
    if M.shared then return M.shared end
    local o = {}
    for k, v in pairs(opts or {}) do o[k] = v end
    o.shared = true
    if o.buffer == nil then o.buffer = false end
    local name = o.name or scriptName()
    o.name = name
    if o.chat == nil then
        o.chat = function(text)
            local chat = rawget(_G, 'sampAddChatMessage') or sampAddChatMessage
            local up = rawget(_G, 'isSampAvailable') or isSampAvailable
            if type(chat) == 'function' and type(up) == 'function' and up() then
                chat(('{9A9A9A}[%s]{FFFFFF} %s'):format(name or 'log', text), -1)
            end
        end
    end
    local path = o.state
    if path == nil or path == true then path = M.statePath() end
    if path == false or not name then path = nil end
    local open = o.openFile or io.open
    if path then
        local userChange = o.onChange
        o.onChange = function(lg)
            local ok, err = writeState(path, open, name, lg.state())
            if userChange then userChange(lg) end
            if not ok then error('cannot save ' .. tostring(path) .. ': ' .. tostring(err)) end
        end
    end
    local lg = M.new(o)
    if path then
        local saved = readStates(path, open)[name]
        if saved then lg.load{level = saved.level, areas = saved.areas} end
    end
    lg.statePath = path
    return lg
end

--[[
    The shared logger, or - when the script has not made one (yet) - a
    logger at the defaults, so a module loaded on its own still works.

    The libraries log through here during startup (akacross.deps repairing
    files, the texture loader), before the entry gets to setup(), and a mod
    that stops in its repair stage never gets there at all. So the fallback
    writes the file too, inside MoonLoader: those lines are on record either
    way, under the script's name, and nothing depends on a logger that may
    never come.
]]
function M.get()
    if M.shared then return M.shared end
    if not fallback then fallback = M.new{buffer = false, file = true} end
    return fallback
end

--[[
    scope(category) -> the same surface as logger.scope(), bound LATE: every
    call resolves the shared logger again (one comparison when it has not
    changed), so a module can take its scope at load, before the entry has
    made the logger.
]]
function M.scope(cat)
    if cat then
        cat = tostring(cat):lower()
        pendingAreas[cat] = true
        if M.shared then M.shared.known[cat] = true end
    end
    local bound, boundTo
    local function target()
        local lg = M.get()
        if lg ~= boundTo then bound, boundTo = lg.scope(cat), lg end
        return bound
    end
    local L = {category = cat}
    for _, name in ipairs({'error', 'warn', 'info', 'debug', 'trace', 'log', 'line', 'enabled'}) do
        L[name] = function(a, ...)
            if a == L then return target()[name](...) end
            return target()[name](a, ...)
        end
    end
    return L
end

return M
