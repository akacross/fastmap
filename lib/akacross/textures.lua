--[[
    akacross.textures - the shared asynchronous ImGui texture loader.

    Disk reads may run in a lanes worker; D3D texture creation always stays on
    the caller's render thread and is limited to one texture per pump.  The
    feature module supplies only policy: whether an asset is ready, where its
    DDS/PNG lives, and (optionally) how to fetch a missing lazy asset.
]]

local M = { _VERSION = '0.1.1' }
local Loader = {}
Loader.__index = Loader

local function defaultExists(path)
    if type(doesFileExist) == 'function' then return doesFileExist(path) end
    local f = path and io.open(path, 'rb')
    if f then f:close(); return true end
    return false
end

local function worker(linda, key, path)
    local t0 = os.clock()
    local file, err = io.open(path, 'rb')
    if not file then linda:send(key, {error = tostring(err)}); return end
    local bytes = file:read('*a')
    file:close()
    if not bytes or #bytes == 0 then
        linda:send(key, {error = 'empty file'})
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
        path = opts.path,
        ready = opts.ready or function() return true end,
        fetch = opts.fetch,
        exists = opts.exists or defaultExists,
        debug = opts.debug or function(message) print('[assets] ' .. message) end,
        queue = {}, reading = {}, pending = {}, failed = {}, fetching = {},
        linda = nil, laneGen = nil,
    }, Loader)
end

function Loader:_syncRead(name, path)
    local t0 = os.clock()
    local file = io.open(path, 'rb')
    local bytes = file and file:read('*a')
    if file then file:close() end
    if bytes and #bytes > 0 then
        self.pending[name] = {bytes = bytes, readMs = (os.clock() - t0) * 1000, sync = true}
    else
        self.failed[name] = true
        self.debug(('%s: file read failed (sync)'):format(name))
    end
end

function Loader:_startRead(name, path)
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
        local ok, err = pcall(self.laneGen, self.linda, 'tex_' .. name, path)
        if ok then self.reading[name] = true; return end
        self.debug('texture loader: lane start failed, sync fallback (' .. tostring(err) .. ')')
    end
    self:_syncRead(name, path)
end

function Loader:want(name)
    if self.textures[name] == nil and not self.failed[name] then self.queue[name] = true end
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
                local path = self.path(name, self.exists)
                if path then self:_startRead(name, path) end
            end
        end
    end

    if self.linda then
        for name in pairs(self.reading) do
            local key, value = self.linda:receive(0, 'tex_' .. name)
            if key and value then
                self.reading[name] = nil
                if value.bytes then
                    self.pending[name] = {bytes = value.bytes, readMs = value.readMs or 0}
                else
                    self.failed[name] = true
                    self.debug(('%s: read failed: %s'):format(name, tostring(value.error)))
                end
            end
        end
    end

    -- D3D work is intentionally rationed to one creation per render tick.
    local name, data = next(self.pending)
    if not name then return end
    self.pending[name] = nil
    local t0 = os.clock()
    local texture = self.imgui.CreateTextureFromFileInMemory(data.bytes, #data.bytes)
    local createMs = (os.clock() - t0) * 1000
    if texture then
        self.textures[name] = texture
        self.debug(('%s: read %.0f ms (%s), create %.0f ms, %.0f KB'):format(
            name, data.readMs or 0, data.sync and 'sync' or 'worker', createMs, #data.bytes / 1024))
    else
        self.failed[name] = true
        self.debug(('%s: texture creation failed after %.0f ms'):format(name, createMs))
    end
end

return M
