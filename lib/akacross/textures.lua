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

    0.3.0 - decode = {maxSize = n | function() return n end}: a PNG or JPEG
    is decoded in the read lane (Windows Imaging Component), box-filtered
    down to at most maxSize (a power of two) a side and handed over as an
    uncompressed DDS. D3DX's own path decodes on the render thread, rounds up
    to a power of two and builds a full mip chain: radio's 344 KB covers took
    157 ms there (a frame-long hitch per cover); a DDS of the same tile takes
    well under one. Each axis is scaled on its own, so the aspect is the
    caller's to keep (UVs are normalised per axis). A file WIC cannot decode
    goes to D3DX as before; the sync fallback never decodes.
]]

--[[
    0.3.1 - one reader lane per loader, fed over its linda, instead of a lane
    per read. A finished lane keeps its thread's Lua state (and the bytes it
    read) until the GC collects its handle, and the handle is a few bytes:
    nothing in the Lua heap asks for that collection. fastmap streams map
    tiles through here; with little else allocating, ~4 MB of address space
    per read piled up until lanes' CreateThread failed with "Not enough
    memory" and lanes aborted the game (sampcmd: __fastfail at
    core.dll+0xFAC1, 26 s after spawning). 300 reads held 1.2 GB.
]]

local M = { _VERSION = '0.3.1' }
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

-- Image bytes -> an A8R8G8B8 DDS no larger than maxSize a side, or nil and
-- why. Runs in the read lane: everything it needs is required here.
local function decode(bytes, maxSize)
    local ok, result = pcall(function()
        local ffi = require('ffi')
        pcall(ffi.cdef, [[
            typedef struct { unsigned long d1; unsigned short d2, d3; unsigned char d4[8]; } AKX_WICGUID;
            long __stdcall CoInitializeEx(void *, unsigned long);
            void __stdcall CoUninitialize(void);
            long __stdcall WICCreateImagingFactory_Proxy(unsigned int, void **);
        ]])
        local ole, wic = ffi.load('ole32'), ffi.load('windowscodecs')
        -- vtable slot `index` of a COM object, called with the object first
        local function call(obj, index, signature, ...)
            local fn = ffi.cast('long (__stdcall *)(void *' .. signature .. ')', ffi.cast('void ***', obj)[0][index])
            return fn(obj, ...)
        end
        local held, out = {}, ffi.new('void *[1]')
        local function get(what, hr)
            if hr < 0 then error(('%s (0x%08X)'):format(what, hr % 4294967296), 0) end
            held[#held + 1] = out[0]
            return out[0]
        end
        local initialized = ole.CoInitializeEx(nil, 0) >= 0
        local done, pixels = pcall(function()
            local factory = get('no WIC factory', wic.WICCreateImagingFactory_Proxy(0x237, out))
            local stream = get('CreateStream failed', call(factory, 14, ', void **', out))
            local buffer = ffi.new('uint8_t[?]', #bytes)
            ffi.copy(buffer, bytes, #bytes)
            local hr = call(stream, 16, ', void *, unsigned long', buffer, #bytes)   -- InitializeFromMemory
            if hr < 0 then error('InitializeFromMemory failed', 0) end
            local decoder = get('no decoder for it', call(factory, 4, ', void *, const void *, int, void **', stream, nil, 1, out))
            local frame = get('GetFrame failed', call(decoder, 13, ', unsigned int, void **', 0, out))
            local converter = get('CreateFormatConverter failed', call(factory, 10, ', void **', out))
            local bgra = ffi.new('AKX_WICGUID', 0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0f})
            hr = call(converter, 8, ', void *, const AKX_WICGUID *, int, void *, double, int', frame, bgra, 0, nil, 0, 0)
            if hr < 0 then error('conversion to BGRA failed', 0) end
            local w, h = ffi.new('unsigned int[1]'), ffi.new('unsigned int[1]')
            if call(converter, 3, ', unsigned int *, unsigned int *', w, h) < 0 then error('GetSize failed', 0) end
            local sw, sh = tonumber(w[0]), tonumber(h[0])
            if sw < 1 or sh < 1 or sw > 8192 or sh > 8192 then error(('%dx%d is out of range'):format(sw, sh), 0) end
            local src = ffi.new('uint8_t[?]', sw * sh * 4)
            hr = call(converter, 7, ', const void *, unsigned int, unsigned int, uint8_t *', nil, sw * 4, sw * sh * 4, src)
            if hr < 0 then error('CopyPixels failed', 0) end
            return {src = src, sw = sw, sh = sh}
        end)
        for i = #held, 1, -1 do call(held[i], 2, '') end   -- Release
        if initialized then ole.CoUninitialize() end
        if not done then error(pixels, 0) end
        local src, sw, sh = pixels.src, pixels.sw, pixels.sh
        -- each axis: the largest power of two within the source and maxSize
        local function side(n) local p = 1; while p * 2 <= n and p * 2 <= maxSize do p = p * 2 end; return p end
        local dw, dh = side(sw), side(sh)
        local dst = ffi.new('uint8_t[?]', dw * dh * 4)
        local xs = ffi.new('int32_t[?]', dw + 1)
        for x = 0, dw do xs[x] = math.floor(x * sw / dw) end
        -- an area average, colour weighted by alpha so clear pixels do not bleed
        for y = 0, dh - 1 do
            local y0, y1 = math.floor(y * sh / dh), math.floor((y + 1) * sh / dh)
            for x = 0, dw - 1 do
                local x0, x1 = xs[x], xs[x + 1]
                local b, g, r, a = 0, 0, 0, 0
                for yy = y0, y1 - 1 do
                    local row = yy * sw * 4
                    for xx = x0, x1 - 1 do
                        local i = row + xx * 4
                        local pa = src[i + 3]
                        b, g, r, a = b + src[i] * pa, g + src[i + 1] * pa, r + src[i + 2] * pa, a + pa
                    end
                end
                local o = (y * dw + x) * 4
                if a > 0 then
                    dst[o], dst[o + 1], dst[o + 2] = math.floor(b / a + 0.5), math.floor(g / a + 0.5), math.floor(r / a + 0.5)
                end
                dst[o + 3] = math.floor(a / ((y1 - y0) * (x1 - x0)) + 0.5)
            end
        end
        local header = ffi.new('uint32_t[32]')
        header[0], header[1], header[2] = 0x20534444, 124, 0x100F   -- 'DDS ', size, CAPS|HEIGHT|WIDTH|PITCH|PIXELFORMAT
        header[3], header[4], header[5], header[7] = dh, dw, dw * 4, 1   -- one level
        header[19], header[20], header[22] = 32, 0x41, 32                -- RGB | ALPHAPIXELS, 32 bits
        header[23], header[24], header[25], header[26] = 0x00FF0000, 0x0000FF00, 0x000000FF, 0xFF000000
        header[27] = 0x1000                                              -- DDSCAPS_TEXTURE
        return ffi.string(header, 128) .. ffi.string(dst, dw * dh * 4)
    end)
    if ok then return result end
    return nil, tostring(result)
end
M._decode = decode   -- for the tests

-- Runs in a lane (so it may use nothing but io and its arguments) and, handed
-- a stand-in linda, as the sync fallback. A range read that comes up short is
-- an error: a truncated pack must not hand the texture creator half a DDS.
local function worker(linda, key, path, offset, size, maxBytes, maxSize)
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
    local readMs = (os.clock() - t0) * 1000
    if maxSize and bytes:sub(1, 4) ~= 'DDS ' then
        t0 = os.clock()
        local dds, err = decode(bytes, maxSize)
        local decodeMs = (os.clock() - t0) * 1000
        -- what WIC cannot read still goes to D3DX, as before 0.3.0
        linda:send(key, {bytes = dds or bytes, readMs = readMs, decodeMs = decodeMs, decodeError = err})
        return
    end
    linda:send(key, {bytes = bytes, readMs = readMs})
end

-- The loader's reader lane: takes read requests off the linda in order and
-- answers each on its own key, for as long as the script runs (lanes cancels
-- it when the script's state closes; the wait wakes for that).
local function reader(linda)
    while true do
        local _, request = linda:receive(1.0, 'read')
        if request then
            local ok, err = pcall(worker, linda, request.key, request.path, request.offset, request.size,
                request.maxBytes, request.maxSize)
            if not ok then linda:send(request.key, {error = tostring(err)}) end
        end
    end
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
        decode = type(opts.decode) == 'table' and opts.decode or nil,
        exists = opts.exists or defaultExists,
        debug = opts.debug or function(message) L.line(message) end,
        queue = {}, reading = {}, retiredReads = {}, pending = {}, failed = {}, fetching = {}, sequence = 0,
        linda = nil, laneGen = nil, reader = nil,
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
            }, reader)
        end)
        if not ok then
            self.laneGen = false
            self.debug('texture loader: lanes unavailable, sync fallback (' .. tostring(err) .. ')')
        end
    end

    -- a reader that died (it should not: each read is pcall'd) is replaced
    local lane = self.reader
    if lane and (lane.status == 'error' or lane.status == 'cancelled' or lane.status == 'done') then lane = nil end
    if self.laneGen and not lane then
        local ok, started = pcall(self.laneGen, self.linda)
        if ok then
            lane, self.reader = started, started
        else
            -- Once, not per texture: a loader streaming map tiles would say it a
            -- hundred times. A lane that will not start does not start later.
            self.laneGen = false
            self.debug('texture loader: lane start failed, sync from now on (' .. tostring(started) .. ')')
        end
    end
    if lane then
        local maxSize = self.decode and self.decode.maxSize
        if type(maxSize) == 'function' then maxSize = maxSize() end
        maxSize = tonumber(maxSize)
        if maxSize and maxSize < 1 then maxSize = nil end
        self.linda:send('read', {key = readKey, path = path, offset = offset, size = size,
            maxBytes = self.maxBytes, maxSize = maxSize})
        self.reading[name] = {key = readKey, lane = lane}
        return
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
                    self.pending[name] = {bytes = value.bytes, readMs = value.readMs or 0,
                        decodeMs = value.decodeMs, decodeError = value.decodeError}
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
        local decoded = ''
        if data.decodeError then decoded = (', WIC: %s - D3DX'):format(data.decodeError)
        elseif data.decodeMs then decoded = (', decode %.0f ms'):format(data.decodeMs) end
        self.debug(('%s: read %.0f ms (%s)%s, create %.0f ms, %.0f KB'):format(
            name, data.readMs or 0, data.sync and 'sync' or 'worker', decoded, createMs, #data.bytes / 1024))
    else
        self.failed[name] = true
        self.debug(('%s: texture creation failed after %.0f ms'):format(name, createMs))
    end
end

return M
