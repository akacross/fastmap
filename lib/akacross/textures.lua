--[[
    akacross.textures - the shared asynchronous ImGui texture loader.

    Disk reads may run in a lanes worker; D3D texture creation always stays on
    the caller's render thread and is limited to one texture per pump.  The
    feature module supplies only policy: whether an asset is ready, where its
    DDS/PNG lives, and (optionally) how to fetch a missing lazy asset.

    0.2.0 - for a cache that streams many small textures out of one file
    (fastmap's map tiles) rather than loading a few whole files once:

      path(name, exists) may return `path, offset, size`: the texture is that
                   byte range of the file, not the whole of it.
      want(name, priority) orders the one-per-pump creations: lowest first
                   (0 when omitted). Wanting a queued name again updates it.
      cancel(name) forgets a request. A read already under way still
                   finishes, but its bytes are dropped instead of becoming a
                   texture nobody asked for any more.
      release(name) frees a loaded texture now, rather than whenever the GC
                   gets to it, and lets `name` be wanted again. Call it from
                   the main loop, never while a frame that drew it is being
                   built: the draw list holds the raw pointer.
]]

local M = { _VERSION = '0.2.0' }
-- Lines go to the script's logger (akacross.log: moonloader.log for warnings
-- and errors, logs\akacross.log for info and above); plain print without it.
local L do
    local ok, logM = pcall(require, 'akacross.log')
    L = (ok and type(logM) == 'table' and logM.scope) and logM.scope('assets') or setmetatable({}, {
        __index = function() return function(fmt, ...)
            print('[assets] ' .. (select('#', ...) > 0 and tostring(fmt):format(...) or tostring(fmt)))
        end end})
end

local Loader = {}
Loader.__index = Loader

local function defaultExists(path)
    if type(doesFileExist) == 'function' then return doesFileExist(path) end
    local f = path and io.open(path, 'rb')
    if f then f:close(); return true end
    return false
end

-- Runs in a lane (so it may use nothing but io and its arguments) and, handed
-- a stand-in linda, as the sync fallback. A range read that comes up short is
-- an error: a truncated pack must not hand the texture creator half a DDS.
local function worker(linda, key, path, offset, size, maxBytes)
    local t0 = os.clock()
    local file, err = io.open(path, 'rb')
    if not file then linda:send(key, {error = tostring(err)}); return end
    local bytes
    if offset then
        local at = file:seek('set', offset)
        bytes = at == offset and file:read(size) or nil
    else
        bytes = file:read(maxBytes and maxBytes + 1 or '*a')
    end
    file:close()
    if not bytes or #bytes == 0 then
        linda:send(key, {error = 'empty file'})
        return
    end
    if size and #bytes ~= size then
        linda:send(key, {error = ('short read: %d of %d bytes'):format(#bytes, size)})
        return
    end
    if maxBytes and #bytes > maxBytes then
        linda:send(key, {error = ('file exceeds %d byte limit'):format(maxBytes)})
        return
    end
    linda:send(key, {bytes = bytes, readMs = (os.clock() - t0) * 1000})
end

function M.new(opts)
    assert(type(opts) == 'table', 'akacross.textures: options required')
    assert(type(opts.textures) == 'table', 'akacross.textures: textures table required')
    assert(type(opts.path) == 'function', 'akacross.textures: path(name) required')
    local imgui = opts.imgui
    if not imgui then imgui = require('akacross.mimgui') end
    return setmetatable({
        imgui = imgui,
        textures = opts.textures,
        maxBytes = opts.maxBytes,
        asyncOnly = opts.asyncOnly == true,
        syncOnly = opts.syncOnly == true,
        path = opts.path,
        ready = opts.ready or function() return true end,
        fetch = opts.fetch,
        exists = opts.exists or defaultExists,
        debug = opts.debug or function(message) L.line(message) end,
        queue = {}, reading = {}, retiredReads = {}, pending = {}, failed = {}, fetching = {}, sequence = 0,
        linda = nil, laneGen = nil,
    }, Loader)
end

function Loader:_syncRead(name, path, offset, size)
    local result
    worker({send = function(_, _, value) result = value end}, name, path, offset, size, self.maxBytes)
    if result and result.bytes then
        self.pending[name] = {bytes = result.bytes, readMs = result.readMs, sync = true}
    else
        self.failed[name] = true
        self.debug(('%s: file read failed (sync): %s'):format(name, tostring(result and result.error)))
    end
end

function Loader:_startRead(name, path, offset, size)
    if self.syncOnly then
        self:_syncRead(name, path, offset, size)
        return
    end
    self.sequence = self.sequence + 1
    local readKey = 'tex_' .. name .. '_' .. self.sequence
    if self.laneGen == nil then
        local ok, err = pcall(function()
            local lanes = require('lanes')
            if lanes.configure then pcall(lanes.configure) end
            self.linda = lanes.linda()
            self.laneGen = lanes.gen('*', {
                package = {path = package.path, cpath = package.cpath},
            }, worker)
        end)
        if not ok then
            self.laneGen = false
            self.debug('texture loader: lanes unavailable, sync fallback (' .. tostring(err) .. ')')
        end
    end

    if self.laneGen then
        local ok, lane = pcall(self.laneGen, self.linda, readKey, path, offset, size, self.maxBytes)
        if ok then self.reading[name] = {key = readKey, lane = lane}; return end
        -- Once, not per texture: a loader streaming map tiles would say it a
        -- hundred times. A lane that will not start does not start later.
        self.laneGen = false
        self.debug('texture loader: lane start failed, sync from now on (' .. tostring(err) .. ')')
    end
    if self.asyncOnly then
        self.failed[name] = true
        self.debug(('%s: asynchronous file read unavailable'):format(name))
        return
    end
    self:_syncRead(name, path, offset, size)
end

function Loader:want(name, priority)
    if self.textures[name] == nil and not self.failed[name] then self.queue[name] = priority or 0 end
end

function Loader:cancel(name)
    self.queue[name] = nil
    self.pending[name] = nil
    if self.reading[name] then
        self.reading[name].name = name
        self.retiredReads[#self.retiredReads + 1] = self.reading[name]
        self.reading[name] = nil
    end
end

function Loader:isBusy(name)
    if self.reading[name] or self.pending[name] or self.queue[name] then return true end
    for _, request in ipairs(self.retiredReads) do if request.name == name then return true end end
    return false
end

function Loader:release(name)
    local texture = self.textures[name]
    self:cancel(name)
    self.failed[name] = nil
    self.textures[name] = nil
    if texture ~= nil and type(self.imgui.ReleaseTexture) == 'function' then
        if type(self.imgui.IsInitialized) == 'function' and not self.imgui.IsInitialized() then return end
        local ok, err = pcall(self.imgui.ReleaseTexture, texture)
        if not ok then self.debug(('%s: release failed: %s'):format(name, tostring(err))) end
    end
end

function Loader:pump()
    for name in pairs(self.queue) do
        if self.textures[name] ~= nil or self.failed[name] then
            self.queue[name] = nil
        elseif not self.reading[name] and not self.pending[name] then
            if not self.ready(name) then
                if self.fetch and not self.fetching[name] then
                    self.fetching[name] = true
                    local function done() self.fetching[name] = nil end
                    if not self.fetch(name, done) then self.fetching[name] = nil end
                end
            else
                local path, offset, size = self.path(name, self.exists)
                if path then self:_startRead(name, path, offset, size) end
            end
        end
    end

    if self.linda then
        for name, request in pairs(self.reading) do
            local key, value = self.linda:receive(0, request.key)
            if key and value then
                self.reading[name] = nil
                if not self.queue[name] or self.failed[name] then
                    -- cancelled while the lane was reading: drop the bytes
                elseif value.bytes then
                    self.pending[name] = {bytes = value.bytes, readMs = value.readMs or 0}
                else
                    self.failed[name] = true
                    self.debug(('%s: read failed: %s'):format(name, tostring(value.error)))
                end
            elseif request.lane and (request.lane.status == 'error' or request.lane.status == 'cancelled') then
                self.reading[name] = nil
                if self.queue[name] then self.failed[name] = true end
                self.debug(('%s: asynchronous file read %s'):format(name, request.lane.status))
            end
        end
        for i = #self.retiredReads, 1, -1 do
            local request = self.retiredReads[i]
            local key = self.linda:receive(0, request.key)
            if key or (request.lane and (request.lane.status == 'error' or request.lane.status == 'cancelled')) then
                table.remove(self.retiredReads, i)
            end
        end
    end

    -- D3D work is intentionally rationed to one creation per render tick:
    -- the most urgent read that has arrived, not whichever the hash yields.
    local name, data, best
    for n, d in pairs(self.pending) do
        local priority = self.queue[n] or 0
        if not name or priority < best then name, data, best = n, d, priority end
    end
    if not name then return end
    self.pending[name] = nil
    local t0 = os.clock()
    local ok, texture = pcall(self.imgui.CreateTextureFromFileInMemory, data.bytes, #data.bytes)
    local createMs = (os.clock() - t0) * 1000
    if ok and texture then
        self.textures[name] = texture
        self.debug(('%s: read %.0f ms (%s), create %.0f ms, %.0f KB'):format(
            name, data.readMs or 0, data.sync and 'sync' or 'worker', createMs, #data.bytes / 1024))
    else
        self.failed[name] = true
        self.debug(('%s: texture creation failed after %.0f ms'):format(name, createMs))
    end
end

return M
