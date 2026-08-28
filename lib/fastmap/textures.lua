--[[
    fastmap.textures - the async map/icon/skin texture loader.

    Lifted from autobind.lua unchanged in behaviour. The design matters and is
    not obvious, so the original comments are kept:

      * a lanes worker reads the file bytes off the game thread, because disk
        stalls live there;
      * the main thread turns bytes into the D3D texture, because that part
        MUST stay on the render thread;
      * creations are staggered to at most ONE per main-loop tick, so four PNG
        decodes can never stack into a single frame.

    `imguiTextures` stays a global because fastmap.lua indexes it directly, the
    same way it did under autobind. `Files` likewise: the entry owns the asset
    paths and this reads `Files.map`, `Files.mapDds`, and so on.
]]

-- Required here rather than read as a global: autobind published every
-- dependency into _G (autobind.lua:759), the standalone entry keeps them
-- local, and this module was lifted across unchanged. See fastmap.lua.
local imgui = require('mimgui')

local M = { _VERSION = '0.1.0' }

-- No skins entry: that atlas is autobind's (its skins/names menus), and the
-- map renderer never samples it.
imguiTextures = {
    map = nil,
    mapHD = nil,
    mapIcons = nil
}

-- Async texture loader (asset plan Phase 0+1). A lanes worker reads the
-- file bytes off the game thread (disk stalls live there); the main thread
-- turns them into the D3D texture (that part MUST stay on the render
-- thread); creations are staggered to at most ONE per main-loop tick so
-- four PNG decodes can never stack into a single frame. Per-texture
-- read/create timings are printed (Phase 0 data for the DDS decision).
local textureLoader = {
    queue = {},     -- name -> true: wanted, waiting on flag/file
    reading = {},   -- name -> true: byte-read lane in flight
    pending = {},   -- name -> {bytes, readMs}: ready to create
    failed = {},    -- name -> true: gave up this session
    linda = nil,
    laneGen = nil
}

local function textureLoaderSyncRead(name, path)
    local t0 = os.clock()
    local file = io.open(path, "rb")
    local bytes = file and file:read("*a")
    if file then file:close() end
    if bytes and #bytes > 0 then
        textureLoader.pending[name] = { bytes = bytes, readMs = (os.clock() - t0) * 1000, sync = true }
    else
        textureLoader.failed[name] = true
        print(string.format("[assets] %s: file read failed (sync)", name))
    end
end

local function textureLoaderStartRead(name, path)
    if textureLoader.laneGen == nil then
        local ok, err = pcall(function()
            -- the dep loop only injects required=true deps into _G and lanes
            -- is required=false - require it directly (cached instance,
            -- already configured by akacross.downloads at dependency time)
            local lanesMod = require('lanes')
            if lanesMod.configure then pcall(lanesMod.configure) end
            textureLoader.linda = lanesMod.linda()
            -- explicit package path/cpath ONLY (same pattern as downloads/
            -- errors lanes): without it lanes tries to transfer MoonLoader's
            -- package.preload C functions into the lane and fails with
            -- "not found in destination transfer database"
            textureLoader.laneGen = lanesMod.gen('*', {
                package = {
                    path = package.path,
                    cpath = package.cpath,
                },
            },
            function(linda, key, filePath)
                local t0 = os.clock()
                local file, openErr = io.open(filePath, "rb")
                if not file then
                    linda:send(key, { error = tostring(openErr) })
                    return
                end
                local bytes = file:read("*a")
                file:close()
                if not bytes or #bytes == 0 then
                    linda:send(key, { error = "empty file" })
                    return
                end
                linda:send(key, { bytes = bytes, readMs = (os.clock() - t0) * 1000 })
            end)
        end)
        if not ok then
            textureLoader.laneGen = false -- lanes unavailable: fall back to sync reads
            debugMessage("texture loader: lanes unavailable, sync fallback (" .. tostring(err) .. ")", false, true)
        end
    end

    if textureLoader.laneGen then
        local ok, err = pcall(textureLoader.laneGen, textureLoader.linda, "tex_" .. name, path)
        if ok then
            textureLoader.reading[name] = true
            return
        end
        debugMessage("texture loader: lane start failed, sync fallback (" .. tostring(err) .. ")", false, true)
    end

    textureLoaderSyncRead(name, path)
end

function M.pump()
    local loader = textureLoader

    for name in pairs(loader.queue) do
        if imguiTextures[name] ~= nil or loader.failed[name] then
            loader.queue[name] = nil
        elseif not loader.reading[name] and not loader.pending[name]
            and safeToCreateTextures[name][0] then
            -- prefer the DXT-compressed variant: ~zero decode vs seconds
            local ddsPath = Files[name .. "Dds"]
            local path = (ddsPath and doesFileExist(ddsPath)) and ddsPath
                or (doesFileExist(Files[name]) and Files[name] or nil)
            if path then
                textureLoaderStartRead(name, path)
            end
        end
    end

    if loader.linda then
        for name in pairs(loader.reading) do
            local key, val = loader.linda:receive(0, "tex_" .. name)
            if key and val then
                loader.reading[name] = nil
                if val.bytes then
                    loader.pending[name] = { bytes = val.bytes, readMs = val.readMs or 0 }
                else
                    loader.failed[name] = true
                    print(string.format("[assets] %s: read failed: %s", name, tostring(val.error)))
                end
            end
        end
    end

    -- at most ONE texture creation per tick: this is the piece that must
    -- run on the render thread, so it is the piece we ration
    local name, data = next(loader.pending)
    if not name then return end
    loader.pending[name] = nil

    local t0 = os.clock()
    local tex = imgui.CreateTextureFromFileInMemory(data.bytes, #data.bytes)
    local createMs = (os.clock() - t0) * 1000
    if tex then
        imguiTextures[name] = tex
        print(string.format("[assets] %s: read %.0f ms (%s), create %.0f ms, %.0f KB",
            name, data.readMs or 0, data.sync and "sync" or "worker", createMs, #data.bytes / 1024))
    else
        loader.failed[name] = true
        print(string.format("[assets] %s: texture creation failed after %.0f ms", name, createMs))
    end
end

-- Request a texture. Idempotent and cheap: renderers may call it every
-- frame (skins/names menus and the HD map request on demand).
function M.want(textureName)
    if imguiTextures[textureName] == nil and not textureLoader.failed[textureName] then
        textureLoader.queue[textureName] = true
    end
end

return M
